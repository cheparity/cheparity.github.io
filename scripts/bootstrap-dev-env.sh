#!/usr/bin/env bash
# Run as a regular user: bash scripts/bootstrap-dev-env.sh
# Installs packages, then pulls and applies dotfiles. On Linux other than Omarchy, use a forwarded SSH agent.
set -euo pipefail

# Ubuntu/Fedora take these general-purpose tools from the system repos.
base_apps=(curl git jq tmux unzip)
# Keep the macOS and Omarchy package lists; Linux mise names differ for two tools.
dev_apps=(neovim tree-sitter-cli lazygit fzf ripgrep fd chezmoi go uv bun nvm difftastic)
brew_dev_apps=(rust gh)
mise_apps=(neovim tree-sitter lazygit fzf ripgrep fd chezmoi go uv bun difftastic rust github-cli)
mac_apps=(p7zip)
fonts=(font-jetbrains-mono-nerd-font font-iosevka-nerd-font)
omarchy_apps=(github-cli 7zip ttf-jetbrains-mono-nerd ttf-iosevka-nerd)
ustc=https://mirrors.ustc.edu.cn

die() { printf '%s\n' "$*" >&2; exit 1; }

ubuntu_deps() (
    local suite="${VERSION_CODENAME:-}" repo=ubuntu
    [[ "$suite" =~ ^[a-z][a-z0-9]*$ ]] || die 'Cannot determine Ubuntu release.'
    [[ "$(dpkg --print-architecture)" == amd64 ]] || repo=ubuntu-ports
    local sources
    sources=$(mktemp --suffix=.list)
    trap 'rm -f -- "$sources"' EXIT
    chmod 644 "$sources"
    printf 'deb [signed-by=/usr/share/keyrings/ubuntu-archive-keyring.gpg] %s/%s %s main universe\n' \
        "$ustc" "$repo" "$suite" "$ustc" "$repo" "$suite-updates" "$ustc" "$repo" "$suite-security" > "$sources"
    local apt_args=(-o "Dir::Etc::sourcelist=$sources" -o 'Dir::Etc::sourceparts=-')
    sudo apt-get "${apt_args[@]}" -o APT::Get::List-Cleanup=false -o APT::Update::Error-Mode=any update
    sudo apt-get "${apt_args[@]}" install -y build-essential procps file ca-certificates fontconfig openssh-client tar xz-utils 7zip "${base_apps[@]}"
)

fedora_deps() {
    local base="$ustc/fedora"
    sudo dnf -y --repo=fedora --repo=updates \
        --setopt=fedora.metalink= --setopt=fedora.mirrorlist= \
        --setopt=updates.metalink= --setopt=updates.mirrorlist= \
        --setopt="fedora.baseurl=$base"'/releases/$releasever/Everything/$basearch/os/' \
        --setopt="updates.baseurl=$base"'/updates/$releasever/Everything/$basearch/' \
        --setopt=fedora.gpgcheck=1 --setopt=updates.gpgcheck=1 \
        install gcc gcc-c++ make patch diffutils findutils procps-ng file ca-certificates fontconfig openssh-clients tar gzip xz 7zip "${base_apps[@]}"
}

install_linux_mise() {
    local tool missing=() installer
    for tool in curl git ssh tar gzip xz unzip sha256sum fc-cache timeout install; do
        command -v "$tool" >/dev/null || missing+=("$tool")
    done
    if (( ${#missing[@]} )); then
        die "Install these prerequisites with your system package manager first: ${missing[*]}"
    fi

    export PATH="$HOME/.local/bin:$PATH"
    if ! command -v mise >/dev/null; then
        printf '%s\n' 'Downloading the mise installer from mise.run...'
        installer=$(curl -fsSL --connect-timeout 8 --max-time 30 https://mise.run) ||
            die 'Could not download the mise installer. Check access to mise.run.'
        [[ -n "$installer" ]] || die 'The mise installer download was empty.'
        timeout 180s env MISE_INSTALL_PATH="$HOME/.local/bin/mise" MISE_INSTALL_MUSL=1 MISE_INSTALL_HELP=0 \
            sh -c "$installer" || die 'mise installation failed or timed out.'
    fi

    printf '%s\n' 'Installing development tools with mise...'
    export MISE_HTTP_TIMEOUT="${MISE_HTTP_TIMEOUT:-20s}"
    export MISE_HTTP_DOWNLOAD_TIMEOUT="${MISE_HTTP_DOWNLOAD_TIMEOUT:-3m}"
    mise -C "$HOME" use --global "${mise_apps[@]}"
}

# nvm is a shell function, not a mise tool. Keep it without editing shell profiles.
install_linux_nvm() (
    local dir="${NVM_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/nvm}" tmp
    local version=v0.41.0 sha=532560c9ecc6ef484279fcc1c600e9346537bc7913b891ffd0ec0caca5072694
    if [[ -s "$dir/nvm.sh" || -s "$HOME/.nvm/nvm.sh" ]]; then return; fi
    # Use nvm's usual default when XDG_CONFIG_HOME is unset.
    if [[ -z "${NVM_DIR:-}" && -z "${XDG_CONFIG_HOME:-}" ]]; then dir="$HOME/.nvm"; fi
    tmp=$(mktemp -d)
    trap 'rm -rf -- "$tmp"' EXIT
    printf '%s\n' 'Downloading nvm from its upstream release...'
    curl -fsSL --connect-timeout 8 --max-time 60 "https://codeload.github.com/nvm-sh/nvm/tar.gz/refs/tags/$version" -o "$tmp/nvm.tar.gz"
    printf '%s  %s\n' "$sha" "$tmp/nvm.tar.gz" | sha256sum -c --status || die 'Checksum mismatch: nvm'
    tar -xzf "$tmp/nvm.tar.gz" -C "$tmp" --strip-components=1 \
        "nvm-${version#v}/nvm.sh" "nvm-${version#v}/nvm-exec" "nvm-${version#v}/bash_completion"
    mkdir -p -- "$dir"
    install -m 755 "$tmp/nvm-exec" "$dir/nvm-exec"
    install -m 644 "$tmp/bash_completion" "$dir/bash_completion"
    install -m 644 "$tmp/nvm.sh" "$dir/nvm.sh"
)

# Keep the same checksummed Nerd Fonts from the NJU mirror.
install_linux_fonts() (
    local version=3.5.1 family sha root target tmp
    root="${XDG_DATA_HOME:-$HOME/.local/share}/fonts"
    mkdir -p -- "$root"
    while read -r family sha; do
        target="$root/nerd-font-$family-$version"
        [[ ! -d "$target" ]] || continue
        tmp=$(mktemp -d "$root/.bootstrap-font.XXXXXXXX")
        trap 'rm -rf -- "$tmp"' EXIT
        curl -fsSL --connect-timeout 8 --max-time 180 "https://mirrors.nju.edu.cn/freebsd-ports/distfiles/nerd-fonts/$version/$family.tar.xz" -o "$tmp/font.tar.xz"
        printf '%s  %s\n' "$sha" "$tmp/font.tar.xz" | sha256sum -c --status || die "Checksum mismatch: $family"
        mkdir "$tmp/fonts"
        tar -xJf "$tmp/font.tar.xz" -C "$tmp/fonts" --no-same-owner --no-same-permissions --wildcards '*.ttf'
        compgen -G "$tmp/fonts/*.ttf" >/dev/null || die "No font files found: $family"
        mv -nT -- "$tmp/fonts" "$target"
        rm -rf -- "$tmp"
        trap - EXIT
    done <<'FONT_SHA256'
JetBrainsMono 04d5e8f903693f9dd13e16f867e994834e681eb3c72c0d337a770dcda09010cf
Iosevka 3b94ea1dc3955756762f977b7677bca671947dd56bc755a6f8465a8e83b5f257
FONT_SHA256
    fc-cache -f "$root"
)

brewfile() {
    printf 'brew "%s"\n' "${dev_apps[@]}" "${brew_dev_apps[@]}"
    printf 'brew "%s" if OS.mac?\n' "${base_apps[@]}" "${mac_apps[@]}"
    printf 'cask "%s" if OS.mac?\n' "${fonts[@]}"
}

install_omarchy() {
    command -v omarchy >/dev/null || die 'This Arch branch requires Omarchy.'
    local repo server
    for repo in core extra omarchy; do
        server=$(pacman-conf --repo "$repo" Server)
        case "${server%%$'\n'*}" in
            https://*.omarchy.cn/*) ;;
            *) die 'Enable the Omarchy China mirrors first (see Omarchy regional defaults); no repositories were changed.' ;;
        esac
    done
    local packages=("${base_apps[@]}" "${dev_apps[@]}" "${omarchy_apps[@]}")
    if ! command -v cargo >/dev/null && ! pacman -Q rustup >/dev/null 2>&1; then
        packages+=(rust)
    fi
    omarchy pkg add "${packages[@]}"
}

sync_dotfiles() {
    local https=https://github.com/cheparity/dotfiles.git
    local ssh=git@github.com:cheparity/dotfiles.git
    local repo="$ssh" source_dir origin
    local transport="$1"
    shift
    if [[ "$transport" == https ]]; then
        if ! gh auth status --hostname github.com >/dev/null 2>&1; then
            [[ -t 0 ]] || die 'Run from a terminal to log in to GitHub.'
            gh auth login --hostname github.com --git-protocol https --web
        fi
        gh auth setup-git --hostname github.com
        repo="$https"
    fi

    source_dir=$("$@" source-path)
    if [[ ! -e "$source_dir/.git" ]]; then
        "$@" init --apply "$repo"
        return
    fi

    origin=$(git -C "$source_dir" config --get remote.origin.url) || die 'The chezmoi checkout has no origin.'
    case "${origin%.git}" in
        "${https%.git}"|"${ssh%.git}"|ssh://git@github.com/cheparity/dotfiles|https://cheparity@github.com/cheparity/dotfiles) ;;
        *) die 'The existing chezmoi checkout is not cheparity/dotfiles; leaving it unchanged.' ;;
    esac
    # Use this run's transport without changing the existing checkout's remote.
    git -C "$source_dir" -c "url.$repo.insteadOf=$origin" pull --ff-only --no-autostash origin
    "$@" apply
}

main() {
    local kernel dotfiles_transport=https
    local chezmoi_cmd=(chezmoi)
    kernel=$(uname -s)
    case "$kernel" in
        Darwin)
            command -v brew >/dev/null || die 'Install Homebrew and add brew to PATH first.'
            brewfile | brew bundle install --file=- --no-upgrade
            ;;
        Linux)
            local ID=unknown VERSION_CODENAME=
            [[ ! -r /etc/os-release ]] || . /etc/os-release
            case "$ID" in
                omarchy) install_omarchy ;;
                arch)
                    if command -v omarchy >/dev/null; then install_omarchy
                    else dotfiles_transport=ssh
                    fi
                    ;;
                ubuntu) ubuntu_deps; dotfiles_transport=ssh ;;
                fedora) fedora_deps; dotfiles_transport=ssh ;;
                *) dotfiles_transport=ssh ;;
            esac
            if [[ "$dotfiles_transport" == ssh ]]; then
                install_linux_mise
                install_linux_nvm
                install_linux_fonts
                chezmoi_cmd=(mise -C "$HOME" exec -- chezmoi)
            fi
            ;;
        *) die "Unsupported operating system: $kernel" ;;
    esac
    # Keep interactive prompts working even when this script is piped to bash.
    if { true </dev/tty; } 2>/dev/null; then
        sync_dotfiles "$dotfiles_transport" "${chezmoi_cmd[@]}" </dev/tty
    else
        sync_dotfiles "$dotfiles_transport" "${chezmoi_cmd[@]}" </dev/null
    fi
    if [[ "$dotfiles_transport" == ssh ]]; then
        printf '%s\n' 'If your shell does not already activate mise, see https://mise.jdx.dev/quickstart.html'
    fi
}

main
