#!/usr/bin/env bash
# The tests often single-quote text containing $
# shellcheck disable=SC2016

# Tests init.sh. The init flake check runs it from a copy of the template.

set -euo pipefail

# shellcheck source=init.sh
source ./init.sh

template=$PWD
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME=$tmp/home XDG_CONFIG_HOME=$tmp/home/.config GIT_CONFIG_NOSYSTEM=1
mkdir "$HOME"

fail() {
  printf 'not ok: %s\n' "$1" >&2
  exit 1
}

assert_eq() {
  local actual=$1 expected=$2 name=$3
  if [[ $actual != "$expected" ]]; then
    fail "$name: expected '$expected', got '$actual'"
  fi
}

# Runs a command that must fail with the expected output.
assert_fails() {
  local expected=$1 output
  shift
  if output=$("$@" 2>&1); then
    fail "$* succeeded"
  fi
  assert_eq "$output" "$expected" "$*"
}

assert_contains() {
  local file=$1 text
  shift
  for text in "$@"; do
    grep -qF -- "$text" "$file" || fail "$file does not contain '$text'"
  done
}

assert_lacks() {
  local file=$1 text
  shift
  for text in "$@"; do
    if grep -qF -- "$text" "$file"; then
      fail "$file contains '$text'"
    fi
  done
}

assert_missing() {
  local path
  for path in "$@"; do
    if [[ -e $path ]]; then
      fail "$path exists"
    fi
  done
}

test_parse_remote() {
  local url expected
  while read -r url expected; do
    parse_remote 'Origin URL' "$url"
    assert_eq "$remote_host $remote_repo_path $remote_web_url" "$expected" "parse_remote $url"
  done <<'EOF'
https://github.com/octo/hello.git github.com octo/hello https://github.com/octo/hello
http://user@git.example.com:3000/octo/hello git.example.com:3000 octo/hello http://git.example.com:3000/octo/hello
git@github.com:octo/hello.git github.com octo/hello https://github.com/octo/hello
ssh://git@git.example.com:2222/group/sub/hello.git git.example.com group/sub/hello https://git.example.com/group/sub/hello
EOF

  assert_fails 'Origin URL cannot contain a query string or fragment.' parse_remote 'Origin URL' 'https://github.com/octo/hello?tab=readme'
  assert_fails 'Unsupported repository URL.' parse_remote 'Repository URL' 'ftp://github.com/octo/hello'
  assert_fails 'Origin URL must identify an owner and repository.' parse_remote 'Origin URL' 'git@github.com:hello.git'
  assert_fails 'Origin URL contains unsupported host or path characters.' parse_remote 'Origin URL' 'https://github.com/octo/hello world'
}

test_check_tangled_remote() {
  local url
  while read -r url; do
    check_tangled_remote "$url"
  done <<'EOF'
https://tangled.org/octo.example.com/hello
https://tangled.org/@octo.example.com/hello
git@tangled.org:octo.example.com/hello
octo.example.com@knot.example.com:did:plc:abcdefghijklmnopqrstuvwx
ssh://git@knot.example.com:2222/did:plc:abcdefghijklmnopqrstuvwx
EOF

  assert_fails 'Unsupported repository URL.' check_tangled_remote 'ftp://tangled.org/octo/hello'
  assert_fails 'Unsupported repository URL.' check_tangled_remote 'https://tangled.org/octo/hello?tab=readme'
  assert_fails 'Unsupported repository URL.' check_tangled_remote 'https://tangled.org/octo/hello world'
  assert_fails 'Tangled repository URL cannot use github.com.' check_tangled_remote 'git@github.com:octo/hello.git'
}

test_slugify() {
  assert_eq "$(slugify 'Hello World')" hello-world 'slugify Hello World'
  assert_eq "$(slugify ' My_App 2! ')" my-app-2 'slugify My_App 2!'
  assert_fails 'Title must produce a package name beginning with a letter.' slugify '2048'
  assert_fails 'Title must produce a package name beginning with a letter.' slugify '!!!'
}

test_rust_crate() {
  assert_eq "$(rust_crate hello-world)" hello_world 'rust_crate hello-world'
  assert_fails 'Title must produce a Rust crate name that is not a keyword or built-in crate.' rust_crate fn
  assert_fails 'Title must produce a Rust crate name that is not a keyword or built-in crate.' rust_crate std
}

test_nix_string() {
  assert_eq "$(nix_string 'Say "hi" to ${USER} \o/')" 'Say \"hi\" to \${USER} \\o/' nix_string
}

test_toml_string() {
  assert_eq "$(toml_string 'Say "hi" to ${USER} \o/')" 'Say \"hi\" to ${USER} \\o/' toml_string
}

# Creates the template's upstream repository, which init.sh fetches to find the
# template commit.
create_upstream() {
  git init --quiet "$tmp/upstream"
  cp -a "$template/." "$tmp/upstream"
  git -C "$tmp/upstream" add -A
  git -C "$tmp/upstream" commit --quiet --message 'feat: template'
  git config --global url."$tmp/upstream".insteadOf "$old_url"
  upstream_commit=$(git -C "$tmp/upstream" rev-parse HEAD)
}

# Copies the template into a new repository with an origin remote.
new_project() {
  local dir=$1 origin=$2
  git init --quiet "$dir"
  cp -a "$template/." "$dir"
  git -C "$dir" remote add origin "$origin"
}

# Checks what init.sh does for every project in the current directory.
assert_initialized() {
  local web_url=$1 slug=$2 email=$3
  assert_missing init.sh init.test.sh template.schema.json
  assert_eq "$(git log --format='%an <%ae> %s')" "Test User <$email> chore: initialize project" 'commits'
  assert_eq "$(git status --porcelain --untracked-files=all)" '' 'worktree status'
  assert_eq "$(jq -r .commit .template.json)" "$upstream_commit" '.template.json commit'
  assert_eq "$(git grep -n -e rust-template -e trev.zip/template -e template/rust -e init.sh -e init.test.sh -- ':!.template.json' ':!.agents/skills/template-sync/SKILL.md' || true)" '' 'template references'
  assert_contains Cargo.toml "name = \"$slug\"" 'version = "0.0.1"' "repository = \"$web_url\""
  assert_contains Cargo.lock "name = \"$slug\"" 'version = "0.0.1"'
  assert_contains flake.nix "pname = \"$slug\";" 'version = "0.0.1";'
  assert_contains LICENSE "Copyright (c) $(date +%Y) Test User"
}

# Checks that a library passes the tests and lints it ships with.
assert_library_works() {
  cargo test --locked --offline
  cargo clippy --locked --offline --all-targets -- -D warnings
  cargo fmt --check
}

test_application() (
  local project=$tmp/hello-world description='Says "hi" to ${USER} \o/'
  new_project "$project" git@github.com:octo/hello-world.git
  cd "$project"
  # "use this template" creates a new commit with the template's tree
  git add -A
  git commit --quiet --message 'Initial commit'
  # The build sandbox has no /usr/bin/env for the shebang
  # GitHub (detected), application, no Gitea, Forgejo mirror, Tangled mirror,
  # no publishing, Zed, VS Code, Claude Code, T3 Code
  printf '%s\n' '' n n y https://git.example.com/octo/hello-world \
    y octo.example.com@knot.example.com:did:plc:abcdefghijklmnopqrstuvwx '' '' '' '' '' |
    bash ./init.sh 'Hello World' "$description"

  assert_initialized https://github.com/octo/hello-world hello-world test@example.com
  assert_eq "$(jq -r .library .template.json)" null '.template.json library'
  assert_eq "$(git remote)" $'forgejo\norigin\ntangled' remotes
  assert_eq "$(git remote get-url tangled)" octo.example.com@knot.example.com:did:plc:abcdefghijklmnopqrstuvwx 'tangled remote'
  [[ -f .tangled/workflows/check.yaml && -f .tangled/workflows/vulnerable.yaml ]] || fail 'Tangled workflows are missing'
  assert_eq "$(head -n 1 README.md)" '# Hello World' 'README title'
  assert_contains README.md "$description" \
    'cargo install hello-world --git https://github.com/octo/hello-world.git' \
    'docker run ghcr.io/octo/hello-world:latest' \
    'https://github.com/octo/hello-world/releases'
  assert_contains Cargo.toml 'description = "Says \"hi\" to ${USER} \\o/"'
  assert_contains flake.nix \
    'description = "Says \"hi\" to \${USER} \\o/";' \
    'mainProgram = "hello-world";' \
    'homepage = "https://github.com/octo/hello-world";' \
    'actions-gh = {' 'actions-fj = {' \
    'name = "Test User";' 'email = "test@example.com";'
  assert_lacks flake.nix "$old_maintainer" 'actions-gt = {' 'renovate-gt = {'
  assert_missing .gitea
  assert_contains .github/renovate.jsonc '"repositories": ["octo/hello-world"]'
  assert_contains .forgejo/renovate.jsonc \
    '"endpoint": "https://git.example.com/api/v1"' \
    '"repositories": ["octo/hello-world"]'
  assert_contains .forgejo/workflows/release.yaml CONTAINER_REGISTRY_PASSWORD
  assert_lacks .forgejo/workflows/release.yaml PACKAGE_REGISTRY_TOKEN
  [[ -f src/main.rs && -d .zed && -d .vscode && -f t3.json ]] || fail 'application files are missing'
  assert_eq "$(git ls-files .claude)" .claude/skills 'tracked .claude files'
  assert_eq "$(readlink .claude/skills)" ../.agents/skills '.claude/skills target'
)

test_application_forgejo() (
  local project=$tmp/hello-fj
  new_project "$project" https://git.example.com/octo/hello-fj.git
  cd "$project"
  git add -A
  git commit --quiet --message 'Initial commit'
  # Forgejo (detected), application, no GitHub, no Gitea, no Tangled, no
  # publishing, no Zed, no VS Code, no Claude Code, no T3 Code
  printf '%s\n' '' n n n n n n n n n | bash ./init.sh 'Hello FJ' 'Says hello'

  assert_initialized https://git.example.com/octo/hello-fj hello-fj test@example.com
  assert_missing .claude .tangled t3.json
  [[ -f .agents/skills/template-sync/SKILL.md ]] || fail '.agents/skills is missing'
  assert_contains README.md \
    'cargo install hello-fj --git https://git.example.com/octo/hello-fj.git' \
    'docker run git.example.com/octo/hello-fj:latest'
  assert_lacks README.md '--index' 'api/packages'
  assert_contains .forgejo/workflows/release.yaml CONTAINER_REGISTRY_PASSWORD
  assert_lacks .forgejo/workflows/release.yaml PACKAGE_REGISTRY_TOKEN
)

test_application_published() (
  local project=$tmp/hello-pub
  new_project "$project" https://gitea.example.com/octo/hello-pub.git
  cd "$project"
  git add -A
  git commit --quiet --message 'Initial commit'
  # Gitea, application, no GitHub, no Forgejo, no Tangled, publishing, no Zed,
  # no VS Code, no Claude Code, no T3 Code
  printf '%s\n' Gitea n n n n y n n n n | bash ./init.sh 'Hello Pub' 'Says hello'

  assert_initialized https://gitea.example.com/octo/hello-pub hello-pub test@example.com
  assert_contains README.md \
    'cargo install hello-pub' \
    '--index sparse+https://gitea.example.com/api/packages/octo/cargo/'
  assert_lacks README.md '--git'
  assert_contains .gitea/workflows/release.yaml \
    'PACKAGE_REGISTRY_TOKEN: ${{ secrets.PACKAGE_TOKEN }}' \
    CONTAINER_REGISTRY_PASSWORD
)

test_library() (
  local project=$tmp/hello-lib
  new_project "$project" https://git.example.com/octo/hello-lib.git
  cd "$project"
  # nix flake init leaves the template uncommitted and init.sh not executable
  chmod -x init.sh
  # The template's author keeps their maintainer entry
  git config user.email Me@Trev.xyz
  # Forgejo (detected), library, no GitHub, Gitea mirror, Tangled mirror, no
  # Zed, no VS Code, no Claude Code, no T3 Code
  printf '%s\n' '' y n y https://gitea.example.com/octo/hello-lib \
    y https://tangled.org/@octo.example.com/hello-lib n n n n |
    bash init.sh 'Hello Lib' 'Says hello'

  assert_initialized https://git.example.com/octo/hello-lib hello-lib Me@Trev.xyz
  assert_eq "$(jq -r .library .template.json)" true '.template.json library'
  assert_contains flake.nix "maintainers = [ $old_maintainer ];"
  assert_eq "$(git remote)" $'gitea\norigin\ntangled' remotes
  assert_eq "$(git remote get-url tangled)" https://tangled.org/@octo.example.com/hello-lib 'tangled remote'
  [[ -d .tangled ]] || fail '.tangled is missing'
  assert_missing src/main.rs .github .zed .vscode .claude t3.json
  assert_contains README.md \
    'index = "sparse+https://git.example.com/api/packages/octo/cargo/"' \
    'cargo add hello-lib --registry forgejo' \
    'prefix=%3E%3D'
  assert_lacks README.md 'cargo install' 'docker run'
  assert_lacks flake.nix mainProgram downloadPage installCheckPhase 'images = {' 'actions-gh = {' 'renovate-gh = {'
  assert_contains .gitea/renovate.jsonc \
    '"endpoint": "https://gitea.example.com/api/v1"' \
    '"repositories": ["octo/hello-lib"]'
  for workflow in .forgejo/workflows/release.yaml .gitea/workflows/release.yaml; do
    assert_contains "$workflow" 'PACKAGES: packages.x86_64-linux.default' PACKAGE_REGISTRY_TOKEN
    assert_lacks "$workflow" CONTAINER_REGISTRY_PASSWORD DELETE_OLD_RELEASE_ARTIFACTS images.x86_64-linux
  done
  assert_lacks CONTRIBUTING.md '### run'
  assert_contains src/lib.rs 'hello_lib::hello("world")'
  assert_library_works
)

test_library_github() (
  local project=$tmp/hello-gh
  new_project "$project" git@github.com:octo/hello-gh.git
  cd "$project"
  git add -A
  git commit --quiet --message 'Initial commit'
  # GitHub (detected), library, no Gitea, no Forgejo, no Tangled, Zed, VS Code,
  # Claude Code, T3 Code
  printf '%s\n' '' y n n n y y y y | bash ./init.sh 'Hello GH' 'Says hello'

  assert_initialized https://github.com/octo/hello-gh hello-gh test@example.com
  assert_eq "$(git remote)" origin remotes
  assert_missing src/main.rs .forgejo .gitea .tangled
  [[ -L .claude/skills ]] || fail '.claude/skills is missing'
  [[ -f t3.json ]] || fail 't3.json is missing'
  assert_contains README.md 'cargo add hello-gh --git https://github.com/octo/hello-gh.git'
  assert_lacks README.md 'cargo install' 'docker run' '--registry'
  assert_contains .github/workflows/release.yaml 'PACKAGES: packages.x86_64-linux.default'
  assert_lacks .github/workflows/release.yaml 'packages: write' CRATES_IO_TOKEN images.x86_64-linux
  assert_library_works
)

test_gitea() (
  local project=$tmp/hello-gitea
  new_project "$project" https://gitea.example.com/octo/hello-gitea.git
  cd "$project"
  git add -A
  git commit --quiet --message 'Initial commit'
  # Gitea, library, GitHub mirror, no Forgejo, no Tangled, no Zed, no VS Code,
  # no Claude Code, no T3 Code
  printf '%s\n' Gitea y y git@github.com:octo/hello-mirror.git n n n n n n | bash ./init.sh 'Hello Gitea' 'Says hello'

  assert_initialized https://gitea.example.com/octo/hello-gitea hello-gitea test@example.com
  assert_eq "$(git remote)" $'github\norigin' remotes
  assert_eq "$(git remote get-url github)" git@github.com:octo/hello-mirror.git 'github remote'
  assert_missing .forgejo .tangled .zed .vscode .claude t3.json
  assert_contains README.md \
    'https://gitea.example.com/octo/hello-gitea/actions?workflow=check.yaml' \
    'logo=gitea' \
    '[registries.gitea]' \
    'index = "sparse+https://gitea.example.com/api/packages/octo/cargo/"' \
    'cargo add hello-gitea --registry gitea'
  assert_contains flake.nix 'actions-gt = {' 'renovate-gt = {' 'actions-gh = {' 'renovate-gh = {'
  assert_lacks flake.nix 'actions-fj = {' 'renovate-fj = {'
  assert_contains .gitea/renovate.jsonc \
    '"platform": "gitea"' \
    '"endpoint": "https://gitea.example.com/api/v1"' \
    '"repositories": ["octo/hello-gitea"]'
  assert_contains .github/renovate.jsonc '"repositories": ["octo/hello-mirror"]'
  for workflow in .github/workflows/release.yaml .gitea/workflows/release.yaml; do
    assert_contains "$workflow" 'PACKAGES: packages.x86_64-linux.default'
  done
  assert_lacks .gitea/workflows/release.yaml CONTAINER_REGISTRY_PASSWORD DELETE_OLD_RELEASE_ARTIFACTS images.x86_64-linux
)

# Runs the t3.json worktree setup script with a direnv stub that logs its calls.
test_t3_worktree_setup() (
  local cmd root=$tmp/t3/root worktree=$tmp/t3/worktree
  cmd=$(jq -r '.scripts[] | select(.runOnWorktreeCreate) | .command' "$template/t3.json")
  assert_eq "$(jq '.scripts[] | select(.runOnWorktreeCreate) | .async' "$template/t3.json")" false \
    'agents wait for the worktree setup script'
  mkdir -p "$tmp/t3/bin"
  printf '#!%s\nprintf "%%s\\n" "$*" >>"$PWD/direnv.log"\n' "$BASH" >"$tmp/t3/bin/direnv"
  chmod +x "$tmp/t3/bin/direnv"

  setup_worktree() {
    rm -rf "$root" "$worktree"
    mkdir -p "$root" "$worktree"
  }
  run_setup() {
    (cd "$worktree" && T3CODE_PROJECT_ROOT=$root PATH=$tmp/t3/bin:$PATH sh -c "$cmd") || fail 't3.json worktree setup failed'
    assert_eq "$(cat "$worktree/direnv.log")" $'allow\nexec . true' 'direnv calls'
  }

  # The project root has no .env or .envrc.local, as after init.sh
  setup_worktree
  run_setup
  assert_missing "$worktree/.env" "$worktree/.envrc.local"

  # The project root's .env and .envrc.local are copied
  setup_worktree
  printf 'KEY=value\n' >"$root/.env"
  printf 'export KEY=value\n' >"$root/.envrc.local"
  run_setup
  assert_eq "$(cat "$worktree/.env")" KEY=value '.env copied from the root'
  assert_eq "$(cat "$worktree/.envrc.local")" 'export KEY=value' '.envrc.local copied from the root'

  # Existing files in the worktree are kept
  setup_worktree
  printf 'KEY=value\n' >"$root/.env"
  printf 'export KEY=value\n' >"$root/.envrc.local"
  printf 'KEY=other\n' >"$worktree/.env"
  printf 'export KEY=other\n' >"$worktree/.envrc.local"
  run_setup
  assert_eq "$(cat "$worktree/.env")" KEY=other 'existing .env'
  assert_eq "$(cat "$worktree/.envrc.local")" 'export KEY=other' 'existing .envrc.local'
)

test_rollback() (
  local project=$tmp/rollback head
  new_project "$project" git@github.com:octo/rollback.git
  cd "$project"
  git add -A
  git commit --quiet --message 'Initial commit'
  head=$(git rev-parse HEAD)

  touch untracked
  assert_fails 'Commit or discard all existing worktree changes before running the initializer.' \
    bash ./init.sh Rollback Rollback </dev/null
  rm untracked

  # The forge is checked before the template is changed
  assert_fails 'Forge must be github, gitea or forgejo.' \
    bash ./init.sh Rollback Rollback < <(printf '%s\n' gitlab)
  assert_fails 'Gitea origin URL cannot use github.com.' \
    bash ./init.sh Rollback Rollback < <(printf '%s\n' gitea)

  # Mirror URLs are read after the template has been changed
  assert_fails 'Unsupported repository URL.' \
    bash ./init.sh Rollback Rollback < <(printf '%s\n' '' n n y ftp://git.example.com/octo/rollback)
  assert_fails 'Gitea repository URL cannot use github.com.' \
    bash ./init.sh Rollback Rollback < <(printf '%s\n' github n y https://github.com/octo/rollback)
  assert_fails 'Unsupported repository URL.' \
    bash ./init.sh Rollback Rollback < <(printf '%s\n' '' n n n y 'https://tangled.org/octo/roll back')
  assert_fails 'Tangled repository URL cannot use github.com.' \
    bash ./init.sh Rollback Rollback < <(printf '%s\n' '' n n n y https://github.com/octo/rollback)
  assert_eq "$(git rev-parse HEAD)" "$head" HEAD
  assert_eq "$(git status --porcelain --untracked-files=all)" '' 'worktree status'
  assert_missing "$tmp"/.rollback.git-*
)

git config --global user.name 'Test User'
git config --global user.email test@example.com
git config --global init.defaultBranch main

# nix fmt can't evaluate the flake in the build sandbox, so run its formatter
mkdir "$tmp/bin"
printf '#!%s\n[[ $* == fmt ]] && TREEFMT_TREE_ROOT=$PWD exec treefmt\nexit 1\n' "$BASH" >"$tmp/bin/nix"
chmod +x "$tmp/bin/nix"
PATH=$tmp/bin:$PATH

create_upstream
for test in test_parse_remote test_check_tangled_remote test_slugify test_rust_crate test_nix_string test_toml_string test_application test_application_forgejo test_application_published test_library test_library_github test_gitea test_t3_worktree_setup test_rollback; do
  "$test"
  printf 'ok: %s\n' "$test"
done
