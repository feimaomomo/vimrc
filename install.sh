#!/usr/bin/env bash
set -euo pipefail

# Portable bootstrap for macOS, Linux workstations, and unprivileged clusters.
# It never needs sudo: missing tools are installed in a Conda-compatible environment.

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
readonly SCRIPT_DIR
readonly CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"
readonly CONFIG_DIR="$CONFIG_HOME/nvim"
readonly DATA_HOME="${XDG_DATA_HOME:-$HOME/.local/share}"
readonly LOCAL_BIN="$HOME/.local/bin"
readonly ENV_PREFIX="${NVIM_ENV_PREFIX:-$DATA_HOME/nvim-portable/env}"
readonly MANAGED_MAMBA_BIN="$LOCAL_BIN/micromamba"
# zmx (session persistence for Kitty's managed remote panes) is not packaged on
# conda-forge. Pin the static release of the feimaomomo/zmx fork (upstream plus
# fixes for reattached panes: reflow, the shell behind full-screen programs,
# Kitty images and the attaching pane's size) and its SHA-256 per platform;
# bump all four together after reviewing a new release.
readonly ZMX_VERSION=1.0.2-fm.2

PACKAGE_MANAGER_BIN=''
MODE=install

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
die() {
	printf '\033[1;31merror:\033[0m %s\n' "$*" >&2
	exit 1
}

usage() {
	cat <<'EOF'
Usage: ./install.sh [--update | --verify]

  no option   Install or restore the versions committed to this repository
  --update    Pull the repository, advance all managed dependencies, then verify
  --verify    Run diagnostics and the full smoke test without changing anything
  -h, --help  Show this help
EOF
}

case ${1:-} in
'') ;;
--update) MODE=update ;;
--verify) MODE=verify ;;
-h | --help)
	usage
	exit 0
	;;
*) die "Unknown option: $1 (try --help)" ;;
esac
(($# <= 1)) || die "Only one mode option may be supplied (try --help)"

download() {
	local url=$1 destination=$2
	[[ "$url" == https://* ]] || die "Refusing non-HTTPS download: $url"
	if command -v curl >/dev/null 2>&1; then
		curl --proto '=https' --proto-redir '=https' -fL --retry 3 --connect-timeout 15 \
			"$url" -o "$destination"
	elif command -v wget >/dev/null 2>&1; then
		wget --https-only -O "$destination" "$url"
	else
		die "curl or wget is required for the initial bootstrap"
	fi
}

file_sha256() {
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum "$1" | awk '{print $1}'
	elif command -v shasum >/dev/null 2>&1; then
		shasum -a 256 "$1" | awk '{print $1}'
	else
		printf 'unavailable'
	fi
}

announce_vendor_installer() {
	local label=$1 installer=$2
	warn "$label is supplied by a mutable vendor URL and cannot be authenticated by this repository"
	log "$label installer SHA-256: $(file_sha256 "$installer")"
}

update_repository() {
	[[ -d "$SCRIPT_DIR/.git" ]] || die "--update requires a Git checkout: $SCRIPT_DIR"
	[[ -z "$(git -C "$SCRIPT_DIR" status --porcelain)" ]] || die \
		"--update requires a clean checkout; commit or stash local changes first"
	git -C "$SCRIPT_DIR" rev-parse --abbrev-ref '@{upstream}' >/dev/null 2>&1 || die \
		"The current branch has no upstream; configure one before --update"

	local old_head new_head
	old_head="$(git -C "$SCRIPT_DIR" rev-parse HEAD)"
	log "Pulling configuration repository"
	git -C "$SCRIPT_DIR" pull --ff-only
	new_head="$(git -C "$SCRIPT_DIR" rev-parse HEAD)"
	if [[ "$old_head" != "$new_head" && ${PORTABLE_NVIM_UPDATE_REEXEC:-0} != 1 ]]; then
		log "Repository changed; restarting the updated installer"
		exec env PORTABLE_NVIM_UPDATE_REEXEC=1 "$SCRIPT_DIR/install.sh" --update
	fi
}

have_modern_nvim() {
	local nvim_bin output
	nvim_bin="$(command -v nvim 2>/dev/null)" || {
		warn "Neovim was not found on PATH"
		return 1
	}
	if ! output="$("$nvim_bin" --version 2>&1)"; then
		warn "Neovim could not start: $nvim_bin"
		printf '%s\n' "$output" >&2
		return 1
	fi
	if ! output="$("$nvim_bin" --clean --headless -i NONE \
		"+lua if vim.fn.has('nvim-0.12') ~= 1 then vim.cmd('cquit') end" +qa 2>&1)"; then
		warn "Neovim started but is not a usable 0.12.x build: $nvim_bin"
		printf '%s\n' "$output" >&2
		return 1
	fi
}

install_micromamba() {
	local platform arch archive_url release_url temporary downloaded_bin
	case "$(uname -s)" in
	Darwin) platform=osx ;;
	Linux) platform=linux ;;
	*) die "Unsupported operating system: $(uname -s)" ;;
	esac
	case "$(uname -m)" in
	x86_64 | amd64) arch=64 ;;
	arm64) [[ "$platform" == osx ]] && arch=arm64 || arch=aarch64 ;;
	aarch64) arch=aarch64 ;;
	ppc64le) arch=ppc64le ;;
	*) die "Unsupported CPU architecture: $(uname -m)" ;;
	esac

	mkdir -p "$LOCAL_BIN"
	temporary="$(mktemp -d "${TMPDIR:-/tmp}/nvim-bootstrap.XXXXXX")"
	trap 'rm -rf "$temporary"' RETURN
	archive_url="https://micro.mamba.pm/api/micromamba/${platform}-${arch}/latest"
	release_url="https://github.com/mamba-org/micromamba-releases/releases/latest/download/micromamba-${platform}-${arch}"
	log "Downloading micromamba (${platform}-${arch})"
	if download "$archive_url" "$temporary/micromamba.tar.bz2" &&
		tar -xjf "$temporary/micromamba.tar.bz2" -C "$temporary" bin/micromamba; then
		downloaded_bin="$temporary/bin/micromamba"
	else
		warn "micro.mamba.pm is unavailable; trying the official GitHub release"
		download "$release_url" "$temporary/micromamba" || die \
			"Could not download micromamba. Configure HTTPS_PROXY, provide micromamba/mamba/conda on PATH, or install $MANAGED_MAMBA_BIN manually"
		downloaded_bin="$temporary/micromamba"
	fi

	chmod 0755 "$downloaded_bin"
	"$downloaded_bin" --version >/dev/null 2>&1 || die "Downloaded micromamba binary could not run on this system"
	install -m 0755 "$downloaded_bin" "$MANAGED_MAMBA_BIN"
	PACKAGE_MANAGER_BIN="$MANAGED_MAMBA_BIN"
	mkdir -p "$DATA_HOME/nvim-portable"
	[[ -d "$DATA_HOME/mamba" ]] || touch "$DATA_HOME/nvim-portable/mamba-root-created-by-nvim"
	touch "$DATA_HOME/nvim-portable/micromamba-installed-by-nvim"
	rm -rf "$temporary"
	trap - RETURN
}

select_package_manager() {
	local manager resolved
	# micromamba 2.8 aborts at startup (tl::bad_expected_access) when its default
	# root prefix exists but is empty. An empty directory holds nothing, so drop it.
	rmdir "$DATA_HOME/mamba" 2>/dev/null || true
	if [[ -x "$MANAGED_MAMBA_BIN" ]]; then
		if "$MANAGED_MAMBA_BIN" --version >/dev/null 2>&1; then
			PACKAGE_MANAGER_BIN="$MANAGED_MAMBA_BIN"
			return
		fi
		warn "Ignoring an unusable micromamba binary at $MANAGED_MAMBA_BIN"
	fi

	for manager in micromamba mamba conda; do
		if resolved="$(command -v "$manager" 2>/dev/null)" &&
			"$manager" --version >/dev/null 2>&1; then
			PACKAGE_MANAGER_BIN="$manager"
			log "Using existing package manager: $resolved"
			return
		fi
	done

	install_micromamba
}

install_portable_tools() {
	local mode=$1
	select_package_manager

	if [[ "$mode" == update && "$PACKAGE_MANAGER_BIN" == "$MANAGED_MAMBA_BIN" ]]; then
		log "Updating managed micromamba"
		"$MANAGED_MAMBA_BIN" self-update -y
		select_package_manager
	fi

	# nvim 0.12.x packages currently link to unibilium's historical
	# libunibilium.so.. SONAME. unibilium 2.1.4 changed that SONAME without an
	# upper-bound-compatible ABI, so keep 2.1.2 until nvim is rebuilt upstream.
	# Node 26 prereleases are also incompatible with the bundled npm 11 CLI.
	local packages=(
		"nvim>=0.12,<0.13" "unibilium=2.1.2" git curl ripgrep fd-find "tree-sitter-cli>=0.26.1"
		clang-tools c-compiler cxx-compiler zsh "tmux>=3.3" lazygit yazi fzf bat zoxide starship
		trash-cli bash-completion cmake ninja "nodejs>=22.19,<25" python lua-language-server pyright
		cmake-language-server ruff pynvim
	)
	local channel_args=(-c conda-forge --override-channels --strict-channel-priority)

	log "Installing portable tools into $ENV_PREFIX"
	if [[ -d "$ENV_PREFIX/conda-meta" ]]; then
		"$PACKAGE_MANAGER_BIN" install -y -p "$ENV_PREFIX" "${channel_args[@]}" "${packages[@]}"
	else
		"$PACKAGE_MANAGER_BIN" create -y -p "$ENV_PREFIX" "${channel_args[@]}" "${packages[@]}"
	fi
	if [[ "$mode" == update ]]; then
		log "Updating all portable packages"
		"$PACKAGE_MANAGER_BIN" update -y -p "$ENV_PREFIX" "${channel_args[@]}" --all
	fi

	# Compiler metapackages include the platform runtime/sysroot needed for
	# parser linking. Prefer their GCC wrappers on Linux and Clang on macOS,
	# then expose stable names because this environment is used through PATH
	# without requiring `conda activate`.
	local candidate cc='' cxx=''
	for candidate in \
		"$ENV_PREFIX/bin/gcc" "$ENV_PREFIX"/bin/*-gcc \
		"$ENV_PREFIX/bin/clang" "$ENV_PREFIX"/bin/*-clang "$ENV_PREFIX"/bin/clang-[0-9]*; do
		if [[ -x "$candidate" && "$candidate" != "$ENV_PREFIX/bin/cc" ]]; then
			cc=$candidate
			break
		fi
	done
	for candidate in \
		"$ENV_PREFIX/bin/g++" "$ENV_PREFIX"/bin/*-g++ \
		"$ENV_PREFIX/bin/clang++" "$ENV_PREFIX"/bin/*-clang++ "$ENV_PREFIX"/bin/clang++-[0-9]*; do
		if [[ -x "$candidate" && "$candidate" != "$ENV_PREFIX/bin/c++" ]]; then
			cxx=$candidate
			break
		fi
	done
	[[ -n "$cc" ]] || die "The portable C compiler is missing after package installation"
	[[ -n "$cxx" ]] || die "The portable C++ compiler is missing after package installation"
	# conda-forge's macOS linker can lag behind Xcode: it cannot read the macOS 27
	# SDK's libSystem.tbd (architecture arm64e.x1), so nothing links. Its Clang
	# builds against that Xcode SDK anyway, so use Apple's toolchain while the
	# portable one cannot link a program.
	if [[ "$(uname -s)" == Darwin ]] && ! links_program "$cc" &&
		xcode-select -p >/dev/null 2>&1 && links_program /usr/bin/cc; then
		warn "The portable C compiler cannot link against this macOS SDK; using Apple's /usr/bin/cc"
		cc=/usr/bin/cc
		cxx=/usr/bin/c++
	fi
	ln -sfn "$([[ "$cc" == "$ENV_PREFIX/bin/"* ]] && printf '%s' "${cc##*/}" || printf '%s' "$cc")" "$ENV_PREFIX/bin/cc"
	ln -sfn "$([[ "$cxx" == "$ENV_PREFIX/bin/"* ]] && printf '%s' "${cxx##*/}" || printf '%s' "$cxx")" "$ENV_PREFIX/bin/c++"

	export PATH="$ENV_PREFIX/bin:$LOCAL_BIN:$PATH"
	export CC="$ENV_PREFIX/bin/cc"
	export CXX="$ENV_PREFIX/bin/c++"
}

# Whether the C compiler $1 can compile, link and run a trivial program.
links_program() {
	local dir status
	dir="$(mktemp -d "${TMPDIR:-/tmp}/nvim-cc-check.XXXXXX")" || return 1
	printf 'int main(void) { return 0; }\n' >"$dir/check.c"
	"$1" "$dir/check.c" -o "$dir/check" >/dev/null 2>&1 && "$dir/check"
	status=$?
	rm -rf "$dir"
	return "$status"
}

zmx_sha256() {
	case $1 in
	linux-x86_64) printf '9d95f37595165e919b98c708d8772f6b73b2345e3f87d97ab8b8cdfd1b58214e' ;;
	linux-aarch64) printf 'c1f16b2ef7f535233298d9c57a7702508bcfd210d73d6d1bf02defff8fd15c7c' ;;
	macos-aarch64) printf '5b4a39cb5c162be758171d00dd79791b10f991dcc6441a1036bda7f6d76bb114' ;;
	macos-x86_64) printf '07957573d4556c9e263778ceb8631c570f62d9201c175bd90a8b534b3ca85daf' ;;
	*) return 1 ;;
	esac
}

# Prints the zmx version of a binary. A private socket directory makes this
# check independent of XDG_RUNTIME_DIR, which some login nodes (ALCF Polaris)
# export without creating it.
zmx_version() {
	local dir version
	dir="$(mktemp -d "${TMPDIR:-/tmp}/nvim-zmx-check.XXXXXX")" || return 1
	version="$(ZMX_DIR="$dir" "$1" version 2>/dev/null | awk '$1 == "zmx" {print $2; exit}')"
	rm -rf "$dir"
	[[ -n "$version" ]] && printf '%s\n' "$version"
}

install_zmx() {
	local os arch platform expected temporary archive actual target="$ENV_PREFIX/bin/zmx"
	if [[ -x "$target" ]] && zmx_version "$target" |
		grep -qxF "$ZMX_VERSION"; then
		log "zmx $ZMX_VERSION is already installed"
		return
	fi
	case "$(uname -s)" in
	Linux) os=linux ;;
	Darwin) os=macos ;;
	*) os=unsupported ;;
	esac
	case "$(uname -m)" in
	x86_64 | amd64) arch=x86_64 ;;
	arm64 | aarch64) arch=aarch64 ;;
	*) arch=unsupported ;;
	esac
	platform="$os-$arch"
	if ! expected="$(zmx_sha256 "$platform")"; then
		warn "No pinned zmx build for $(uname -s) $(uname -m); Kitty's zmx backend is unavailable here"
		return
	fi
	temporary="$(mktemp -d "${TMPDIR:-/tmp}/nvim-zmx.XXXXXX")"
	trap 'rm -rf "$temporary"' RETURN
	archive="$temporary/zmx.tar.gz"
	log "Installing zmx $ZMX_VERSION ($platform) into $ENV_PREFIX/bin"
	if ! (download "https://github.com/feimaomomo/zmx/releases/download/v$ZMX_VERSION/zmx-$ZMX_VERSION-$platform.tar.gz" "$archive"); then
		warn "Could not download zmx (configure HTTPS_PROXY if needed); Kitty's zmx backend is unavailable here"
		return
	fi
	actual="$(file_sha256 "$archive")"
	[[ "$actual" == "$expected" ]] || { rm -rf "$temporary"; die "zmx archive SHA-256 mismatch: expected $expected, got $actual"; }
	tar -xzf "$archive" -C "$temporary" zmx
	zmx_version "$temporary/zmx" >/dev/null || { rm -rf "$temporary"; die "Downloaded zmx binary could not run on this system"; }
	mkdir -p "$ENV_PREFIX/bin"
	install -m 0755 "$temporary/zmx" "$target"
	rm -rf "$temporary"
	trap - RETURN
}

install_ai_tools() {
	local mode=$1 temporary installer

	temporary="$(mktemp -d "${TMPDIR:-/tmp}/nvim-ai-tools.XXXXXX")"
	trap 'rm -rf "$temporary"' RETURN
	mkdir -p "$DATA_HOME/nvim-portable"

	if [[ "$mode" == update ]] || ! command -v codex >/dev/null 2>&1; then
		installer="$temporary/codex-install.sh"
		log "Installing or updating Codex CLI"
		download "https://chatgpt.com/codex/install.sh" "$installer"
		announce_vendor_installer "Codex CLI" "$installer"
		sh "$installer"
		hash -r 2>/dev/null || true
		command -v codex >/dev/null 2>&1 || die "Codex installer completed but codex is not on PATH"
		touch "$DATA_HOME/nvim-portable/codex-installed-by-nvim"
	else
		log "Codex CLI is already installed; keeping its current version"
	fi

	if [[ "$mode" == update ]] || ! command -v claude >/dev/null 2>&1; then
		installer="$temporary/claude-install.sh"
		log "Installing or updating Claude Code CLI"
		download "https://claude.ai/install.sh" "$installer"
		announce_vendor_installer "Claude Code CLI" "$installer"
		bash "$installer"
		hash -r 2>/dev/null || true
		command -v claude >/dev/null 2>&1 || die "Claude installer completed but claude is not on PATH"
		touch "$DATA_HOME/nvim-portable/claude-installed-by-nvim"
	else
		log "Claude Code CLI is already installed; keeping its current version"
	fi

	if [[ "$mode" == update ]] || ! command -v pi >/dev/null 2>&1; then
		installer="$temporary/pi-install.sh"
		log "Installing or updating Pi agent CLI"
		download "https://pi.dev/install.sh" "$installer"
		announce_vendor_installer "Pi agent CLI" "$installer"
		sh "$installer"
		hash -r 2>/dev/null || true
		command -v pi >/dev/null 2>&1 || die "Pi installer completed but pi is not on PATH"
		command -v pi >"$DATA_HOME/nvim-portable/pi-installed-by-nvim"
	else
		log "Pi agent CLI is already installed; keeping its current version"
	fi

	rm -rf "$temporary"
	trap - RETURN
}

install_agent_global_memory() {
	local claude_dir="$HOME/.claude"
	local codex_dir="$HOME/.codex"
	local pi_dir="$HOME/.pi/agent"
	local claude_memory="$claude_dir/CLAUDE.md"
	local codex_memory="$codex_dir/AGENTS.md"
	local pi_memory="$pi_dir/AGENTS.md"
	local temporary

	temporary="$(mktemp "${TMPDIR:-/tmp}/agent-global-memory.XXXXXX")"
	cat >"$temporary" <<'EOF'
# CLAUDE.md

- Make routine, reversible decisions independently. Ask when ambiguity affects behavior, scope, or data handling.
- Point out a simpler approach when it would materially reduce complexity.
- Keep changes focused and follow the repository’s style. Add abstractions only when the current task needs them.
- For complex tasks, briefly state the plan and what success looks like.
- When fixing a bug, try to reproduce it first, then verify the fix. Report what you checked and any remaining uncertainty.
EOF

	mkdir -p "$claude_dir" "$codex_dir" "$pi_dir"
	if [[ -e "$claude_memory" ]] && ! cmp -s "$temporary" "$claude_memory"; then
		backup_once "$claude_memory"
	fi
	install -m 0644 "$temporary" "$claude_memory"
	rm -f "$temporary"

	if [[ ! -L "$codex_memory" || "$(readlink "$codex_memory" 2>/dev/null || true)" != "$claude_memory" ]]; then
		if [[ -d "$codex_memory" ]]; then
			die "Cannot replace directory with agent global memory link: $codex_memory"
		fi
		if [[ -e "$codex_memory" || -L "$codex_memory" ]]; then
			backup_once "$codex_memory"
			rm -f "$codex_memory"
		fi
		ln -s "$claude_memory" "$codex_memory"
	fi

	if [[ ! -L "$pi_memory" || "$(readlink "$pi_memory" 2>/dev/null || true)" != "$claude_memory" ]]; then
		if [[ -d "$pi_memory" ]]; then
			die "Cannot replace directory with agent global memory link: $pi_memory"
		fi
		if [[ -e "$pi_memory" || -L "$pi_memory" ]]; then
			backup_once "$pi_memory"
			rm -f "$pi_memory"
		fi
		ln -s "$claude_memory" "$pi_memory"
	fi
	log "Installed shared agent global memory for Claude, Codex, and Pi"
}

install_pi_settings() {
	local source_dir="$SCRIPT_DIR/pi/agent"
	local pi_dir="$HOME/.pi/agent"
	local relative source destination

	[[ -d "$source_dir" ]] || die "Missing managed Pi configuration: $source_dir"
	mkdir -p "$pi_dir"
	while IFS= read -r relative; do
		source="$source_dir/$relative"
		destination="$pi_dir/$relative"
		mkdir -p "$(dirname "$destination")"
		if [[ -e "$destination" ]] && ! cmp -s "$source" "$destination"; then
			backup_once "$destination"
		fi
		install -m 0644 "$source" "$destination"
	done < <(cd "$source_dir" && find . -type f ! -path './package.json' ! -path './package-lock.json' -print | sed 's#^./##' | sort)
	log "Installed Pi settings, local extensions, and local skills"
}

update_pi_package_locks() {
	local source_dir="$SCRIPT_DIR/pi/agent" package
	local packages=()

	command -v npm >/dev/null 2>&1 || die "npm is required to update Pi extension packages"
	while IFS= read -r package; do
		packages+=("$package@latest")
	done < <(node -e '
const manifest = require(process.argv[1]);
for (const name of Object.keys(manifest.dependencies || {}).sort()) console.log(name);
' "$source_dir/package.json")
	((${#packages[@]})) || die "No Pi extension dependencies are declared"

	log "Advancing Pi extension manifest and lock to reviewed upstream releases"
	(
		cd "$source_dir"
		npm install --package-lock-only --ignore-scripts --legacy-peer-deps --save-exact "${packages[@]}"
	)
}

# Every package the lock file pins (except dev and absent optional ones) is
# installed under $1/node_modules at exactly its locked version.
pi_packages_installed() {
	node - "$1" <<'NODE'
const fs = require("node:fs");
const path = require("node:path");
const root = process.argv[2];
const lock = JSON.parse(fs.readFileSync(path.join(root, "package-lock.json"), "utf8"));
if (lock.lockfileVersion < 2 || !lock.packages) process.exit(1);
for (const [location, entry] of Object.entries(lock.packages)) {
  if (!location || entry.dev || entry.link) continue;
  let installed;
  try {
    installed = JSON.parse(fs.readFileSync(path.join(root, location, "package.json"), "utf8"));
  } catch {
    // Optional packages are only installed on matching platforms, and
    // --legacy-peer-deps leaves peer dependencies out.
    if (entry.optional || entry.peer) continue;
    process.exit(1);
  }
  if (entry.version && installed.version !== entry.version) process.exit(1);
}
NODE
}

sync_pi_packages() {
	local source_dir="$SCRIPT_DIR/pi/agent"
	local npm_dir="$HOME/.pi/agent/npm"

	command -v pi >/dev/null 2>&1 || return 0
	if ! command -v npm >/dev/null 2>&1; then
		warn "npm is unavailable; Pi settings were installed but its packages could not be restored"
		return 0
	fi
	mkdir -p "$npm_dir"
	install -m 0644 "$source_dir/package.json" "$npm_dir/package.json"
	install -m 0644 "$source_dir/package-lock.json" "$npm_dir/package-lock.json"
	# `npm ci` deletes and reinstalls every package. Skip it only when the
	# last one succeeded for these exact files and Node/npm versions, and every
	# locked package is still installed at its version; anything else
	# (a new machine, a changed lock, a damaged tree) reinstalls.
	local stamp_file="$npm_dir/.portable-npm-stamp" stamp
	stamp="$(file_sha256 "$npm_dir/package.json") $(file_sha256 "$npm_dir/package-lock.json") node=$(node --version 2>/dev/null || true) npm=$(npm --version 2>/dev/null || true)"
	if [[ "$stamp" != *unavailable* && -f "$stamp_file" && "$(cat "$stamp_file")" == "$stamp" ]] &&
		pi_packages_installed "$npm_dir"; then
		log "Pinned Pi packages are already installed"
	else
		rm -f "$stamp_file"
		log "Restoring pinned Pi packages"
		# pi-vim imports the host API at runtime. Keep a local, locked copy because
		# Node cannot resolve the separately installed global/managed Pi package on
		# every platform (notably Pi's releases-v1 layout on Linux).
		(
			cd "$npm_dir"
			npm ci --omit=dev --legacy-peer-deps
		)
		pi_packages_installed "$npm_dir" || die "Pi packages do not match $npm_dir/package-lock.json after npm ci"
		[[ "$stamp" == *unavailable* ]] || printf '%s\n' "$stamp" >"$stamp_file"
	fi
	node - "$npm_dir" <<'NODE'
const fs = require("node:fs");
const path = require("node:path");
const root = process.argv[2];
const piVim = require.resolve("pi-vim/package.json", { paths: [root] });
const peer = path.join(path.dirname(path.dirname(piVim)), "@earendil-works", "pi-coding-agent", "package.json");
fs.accessSync(peer, fs.constants.R_OK);
NODE
}

install_claude_settings() {
	local claude_dir="$HOME/.claude"
	local settings="$claude_dir/settings.json"
	local temporary

	mkdir -p "$claude_dir"
	temporary="$(mktemp "${TMPDIR:-/tmp}/claude-settings.XXXXXX")"

	if [[ ! -s "$settings" ]]; then
		printf '{\n  "editorMode": "vim"\n}\n' >"$temporary"
	elif command -v python3 >/dev/null 2>&1; then
		python3 - "$settings" "$temporary" <<'PY'
import json
import sys

source, destination = sys.argv[1:]
with open(source, encoding="utf-8") as handle:
    settings = json.load(handle)
if not isinstance(settings, dict):
    raise SystemExit(f"Claude settings must contain a JSON object: {source}")
settings["editorMode"] = "vim"
with open(destination, "w", encoding="utf-8") as handle:
    json.dump(settings, handle, ensure_ascii=False, indent=2)
    handle.write("\n")
PY
	else
		rm -f "$temporary"
		die "python3 is required to preserve and update existing Claude settings: $settings"
	fi

	if [[ -e "$settings" ]] && cmp -s "$temporary" "$settings"; then
		rm -f "$temporary"
		log "Claude Code Vim mode is already configured"
		return
	fi
	[[ -e "$settings" ]] && backup_once "$settings"
	install -m 0600 "$temporary" "$settings"
	rm -f "$temporary"
	log "Configured Claude Code to use Vim mode"
}

sync_shell_plugins() {
	local mode=$1 plugin_root="$DATA_HOME/nvim-portable/zsh" name url destination
	mkdir -p "$plugin_root"
	while read -r name url; do
		destination="$plugin_root/$name"
		if [[ ! -d "$destination/.git" ]]; then
			log "Installing zsh plugin: $name"
			git clone --depth 1 "$url" "$destination"
		elif [[ -n "$(git -C "$destination" status --porcelain)" ]]; then
			warn "Skipping modified zsh plugin checkout: $destination"
		elif [[ "$mode" == update ]]; then
			log "Updating zsh plugin: $name"
			git -C "$destination" pull --ff-only
		else
			log "Zsh plugin is already installed; keeping its current revision: $name"
		fi
	done <<'EOF'
zsh-autosuggestions https://github.com/zsh-users/zsh-autosuggestions.git
fast-syntax-highlighting https://github.com/zdharma-continuum/fast-syntax-highlighting.git
EOF
}

backup_once() {
	local path=$1
	[[ ! -e "$path" || -e "$path.pre-nvim-dotfiles" ]] || cp -p "$path" "$path.pre-nvim-dotfiles"
}

install_managed_block() {
	local destination=$1 block=$2 start='# >>> portable-nvim >>>' end='# <<< portable-nvim <<<' temporary
	mkdir -p "$(dirname "$destination")"
	touch "$destination"
	if grep -Fq "$start" "$destination"; then
		temporary="$(mktemp "${TMPDIR:-/tmp}/nvim-shell.XXXXXX")"
		awk -v start="$start" -v end="$end" '
      $0 == start { skipping=1; next }
      $0 == end { skipping=0; next }
      !skipping { print }
    ' "$destination" >"$temporary"
		mv "$temporary" "$destination"
	else
		backup_once "$destination"
	fi
	printf '\n%s\n%s\n%s\n' "$start" "$block" "$end" >>"$destination"
}

link_config() {
	mkdir -p "$(dirname "$CONFIG_DIR")"
	if [[ "$SCRIPT_DIR" == "$CONFIG_DIR" ]]; then
		return
	fi
	if [[ -L "$CONFIG_DIR" && "$(cd -- "$CONFIG_DIR" && pwd -P)" == "$SCRIPT_DIR" ]]; then
		return
	fi
	if [[ -e "$CONFIG_DIR" || -L "$CONFIG_DIR" ]]; then
		local backup
		backup="${CONFIG_DIR}.backup.$(date +%Y%m%d-%H%M%S)"
		warn "Moving existing Neovim config to $backup"
		mv "$CONFIG_DIR" "$backup"
	fi
	ln -s "$SCRIPT_DIR" "$CONFIG_DIR"
}

install_shell_config() {
	# This line is installed literally so the destination shell expands its variables.
	# shellcheck disable=SC2016
	local source_line='[ -r "${XDG_CONFIG_HOME:-$HOME/.config}/nvim/shell/common.sh" ] && . "${XDG_CONFIG_HOME:-$HOME/.config}/nvim/shell/common.sh"'
	install_managed_block "$HOME/.zshrc" "$source_line
[ -r \"\${XDG_CONFIG_HOME:-\$HOME/.config}/nvim/shell/zshrc\" ] && . \"\${XDG_CONFIG_HOME:-\$HOME/.config}/nvim/shell/zshrc\""
	install_managed_block "$HOME/.bashrc" "$source_line
[ -r \"\${XDG_CONFIG_HOME:-\$HOME/.config}/nvim/shell/bashrc\" ] && . \"\${XDG_CONFIG_HOME:-\$HOME/.config}/nvim/shell/bashrc\""
	install_managed_block "$HOME/.tmux.conf" "source-file \"$CONFIG_DIR/tmux.conf\""
	if command -v tmux >/dev/null 2>&1 && tmux list-sessions >/dev/null 2>&1; then
		tmux source-file "$HOME/.tmux.conf" || warn "Could not reload the running tmux server"
	fi

	local fish_dir="${XDG_CONFIG_HOME:-$HOME/.config}/fish/conf.d"
	local fish_file="$fish_dir/portable-nvim.fish"
	mkdir -p "$fish_dir"
	backup_once "$fish_file"
	ln -sfn "$CONFIG_DIR/shell/config.fish" "$fish_file"
}

install_yazi_config() {
	local yazi_dir="$CONFIG_HOME/yazi"
	local name yazi_file yazi_source
	local installed=0
	mkdir -p "$yazi_dir"
	# init.lua defines the size_and_mtime linemode that yazi.toml selects. Yazi
	# only validates that name's length, so a host with yazi.toml but no init.lua
	# silently prints the literal string "size_and_mtime" on every row.
	for name in yazi.toml init.lua; do
		yazi_file="$yazi_dir/$name"
		yazi_source="$CONFIG_DIR/yazi/$name"
		if [[ -L "$yazi_file" && "$(readlink "$yazi_file")" == "$yazi_source" ]]; then
			continue
		fi
		backup_once "$yazi_file"
		ln -sfn "$yazi_source" "$yazi_file"
		installed=1
	done
	if (( installed )); then
		log "Installed Yazi configuration"
	fi
}

install_lazygit_config() {
	local lazygit_dir lazygit_file
	local lazygit_source="$CONFIG_DIR/lazygit/config.yml"

	if command -v lazygit >/dev/null 2>&1; then
		lazygit_dir="$(lazygit --print-config-dir)"
	elif [[ "$(uname -s)" == Darwin ]]; then
		lazygit_dir="$HOME/Library/Application Support/lazygit"
	else
		lazygit_dir="$CONFIG_HOME/lazygit"
	fi
	lazygit_file="$lazygit_dir/config.yml"
	mkdir -p "$lazygit_dir"
	if [[ -L "$lazygit_file" && "$(readlink "$lazygit_file")" == "$lazygit_source" ]]; then
		return
	fi
	backup_once "$lazygit_file"
	ln -sfn "$lazygit_source" "$lazygit_file"
	log "Installed LazyGit configuration"
}

assert_config_loads() {
	have_modern_nvim || die "Neovim 0.12.x is required by this configuration"
	local active_config
	active_config="$(nvim --clean --headless -i NONE \
		"+lua io.stdout:write(vim.fn.stdpath('config'))" +qa 2>/dev/null)"
	[[ "$active_config" == "$CONFIG_DIR" ]] || die \
		"Neovim is using $active_config instead of $CONFIG_DIR (check NVIM_APPNAME and XDG_CONFIG_HOME)"
	nvim --headless -i NONE \
		"+lua if vim.g.portable_nvim_loaded ~= 1 then vim.cmd('cquit') end" +qa \
		>/dev/null 2>&1 || die "Neovim could not fully load $CONFIG_DIR/init.lua"
}

# What a full parser build depends on, one per line; fails if any is unknown.
treesitter_stamp() {
	local commit cli compiler nvim_version
	commit="$(git -C "$DATA_HOME/nvim/lazy/nvim-treesitter" rev-parse HEAD 2>/dev/null)" || return 1
	cli="$(tree-sitter --version 2>/dev/null | awk 'NR == 1')"
	compiler="$(readlink "$ENV_PREFIX/bin/cc" 2>/dev/null || true) $("${CC:-cc}" --version 2>/dev/null | awk 'NR == 1')"
	nvim_version="$(nvim --version 2>/dev/null | awk 'NR == 1')"
	[[ -n "$commit" && -n "$cli" && "$compiler" != " " && -n "$nvim_version" ]] || return 1
	printf 'nvim-treesitter %s\n%s\ncc %s\n%s\n' "$commit" "$cli" "$compiler" "$nvim_version"
}

sync_plugins() {
	local mode=$1
	assert_config_loads
	if [[ "$mode" == update ]]; then
		rm -f "$DATA_HOME/nvim/site/.portable-treesitter-stamp"
		log "Updating lazy.nvim plugins and lock file"
		nvim --headless "+Lazy! update" +qa
		log "Updating Treesitter parsers"
		nvim --headless -i NONE "+PortableTSUpdate" +qa
	else
		# `sync` would also update the plugins and rewrite the lock file;
		# `restore` checks every plugin out at its committed lock commit. It
		# must run first: every Lazy operation rewrites the lock file from the
		# installed commits, so a `clean` before it would replace the lock.
		log "Synchronizing lazy.nvim plugins to the committed lock file"
		nvim --headless "+Lazy! restore" "+Lazy! clean" +qa
		# Rebuilding all parsers is the slow part of a re-run. Build only the
		# missing ones while nvim-treesitter, the tree-sitter CLI, the C
		# compiler and Neovim are what the last successful full build used;
		# if any of them changed or cannot be identified, rebuild them all.
		local stamp_file="$DATA_HOME/nvim/site/.portable-treesitter-stamp" stamp force=1
		stamp="$(treesitter_stamp)" || stamp=""
		if [[ -n "$stamp" && -f "$stamp_file" && "$(cat "$stamp_file")" == "$stamp" ]]; then
			force=0
			log "Installing missing Treesitter parsers (the pinned build is unchanged)"
		else
			rm -f "$stamp_file"
			log "Installing pinned Treesitter parsers"
		fi
		PORTABLE_TS_FORCE=$force nvim --headless -i NONE "+PortableTSInstall" +qa
		if [[ -n "$stamp" ]]; then
			mkdir -p "${stamp_file%/*}"
			printf '%s\n' "$stamp" >"$stamp_file"
		fi
	fi
}

verify_installation() (
	export PORTABLE_NVIM_VERIFY=1
	log "Verifying the installed configuration in fresh Neovim processes"
	assert_config_loads
	"$SCRIPT_DIR/bin/nvim-doctor"
	"$SCRIPT_DIR/tests/smoke.sh"
	log "Verification complete"
)

main() {
	if ((EUID == 0)) && [[ -n ${SUDO_USER:-} ]]; then
		die "Do not run this installer with sudo; run it as your normal user ($SUDO_USER)"
	fi

	export PATH="$LOCAL_BIN:$PATH"
	[[ -d "$ENV_PREFIX/bin" ]] && export PATH="$ENV_PREFIX/bin:$PATH"
	if [[ "$MODE" == verify ]]; then
		verify_installation
		return
	fi
	[[ "$MODE" == update ]] && update_repository

	link_config
	install_agent_global_memory
	install_claude_settings
	install_pi_settings
	install_portable_tools "$MODE"
	install_zmx
	sync_shell_plugins "$MODE"
	install_shell_config
	install_yazi_config
	install_lazygit_config
	install_ai_tools "$MODE"
	[[ "$MODE" == update ]] && update_pi_package_locks
	sync_pi_packages
	sync_plugins "$MODE"
	verify_installation

	log "$MODE complete"
	printf '    Restart your shell, then run: nvim\n'
	printf '    Run codex, claude, and pi once to complete their individual sign-in flows.\n'
	if [[ "$MODE" == update ]]; then
		printf '    Review and commit updated lock files with: git status --short\n'
	fi
}

main
