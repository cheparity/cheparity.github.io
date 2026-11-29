#!/usr/bin/env bash
# Run as a regular user: bash scripts/bootstrap-dev-env.sh
# Installs packages, then pulls and applies dotfiles. On Ubuntu/Fedora, use a forwarded SSH agent.
set -euo pipefail

# Ubuntu/Fedora take these general-purpose tools from the system repos.
base_apps=(curl git jq tmux unzip)
# Editors, workflow tools and language toolchains use the same Brewfile.
dev_apps=(neovim tree-sitter-cli lazygit fzf ripgrep fd chezmoi go uv bun nvm difftastic)
brew_dev_apps=(rust gh)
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
    sudo apt-get "${apt_args[@]}" install -y build-essential procps file ca-certificates fontconfig tar xz-utils 7zip "${base_apps[@]}"
)

fedora_deps() {
    local base="$ustc/fedora"
    sudo dnf -y --repo=fedora --repo=updates \
        --setopt=fedora.metalink= --setopt=fedora.mirrorlist= \
        --setopt=updates.metalink= --setopt=updates.mirrorlist= \
        --setopt="fedora.baseurl=$base"'/releases/$releasever/Everything/$basearch/os/' \
        --setopt="updates.baseurl=$base"'/updates/$releasever/Everything/$basearch/' \
        --setopt=fedora.gpgcheck=1 --setopt=updates.gpgcheck=1 \
        install gcc gcc-c++ make patch diffutils findutils procps-ng file ca-certificates fontconfig tar xz 7zip "${base_apps[@]}"
}

linux_brew() {
    export HOMEBREW_BREW_GIT_REMOTE="$ustc/brew.git"
    export HOMEBREW_API_DOMAIN="$ustc/homebrew-bottles/api"
    export HOMEBREW_ARTIFACT_DOMAIN="$ustc/homebrew-bottles"
    export HOMEBREW_ARTIFACT_DOMAIN_NO_FALLBACK=1
    export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ANALYTICS=1
    unset HOMEBREW_BOTTLE_DOMAIN HOMEBREW_NO_INSTALL_FROM_API
    local default_brew=/home/linuxbrew/.linuxbrew/bin/brew
    if ! command -v brew >/dev/null; then
        if [[ ! -x "$default_brew" ]]; then
            local installer
            installer=$(curl -fsSL "$ustc/misc/brew-install.sh")
            /bin/bash -c "$installer" </dev/tty
        fi
        local brew_env
        brew_env=$("$default_brew" shellenv bash)
        eval "$brew_env"
    fi
}

# Font casks download from GitHub Releases, not the bottle mirror. On Linux,
# install the same archives from NJU, verified against the upstream cask SHAs.
install_linux_fonts() (
    local version=3.5.1 family sha root target tmp
    root="${XDG_DATA_HOME:-$HOME/.local/share}/fonts"
    mkdir -p -- "$root"
    while read -r family sha; do
        target="$root/nerd-font-$family-$version"
        [[ ! -d "$target" ]] || continue
        tmp=$(mktemp -d "$root/.bootstrap-font.XXXXXXXX")
        trap 'rm -rf -- "$tmp"' EXIT
        curl -fsSL "https://mirrors.nju.edu.cn/freebsd-ports/distfiles/nerd-fonts/$version/$family.tar.xz" -o "$tmp/font.tar.xz"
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
    if [[ "$1" == https ]]; then
        if ! gh auth status --hostname github.com >/dev/null 2>&1; then
            [[ -t 0 ]] || die 'Run from a terminal to log in to GitHub.'
            gh auth login --hostname github.com --git-protocol https --web
        fi
        gh auth setup-git --hostname github.com
        repo="$https"
    fi

    source_dir=$(chezmoi source-path)
    if [[ ! -e "$source_dir/.git" ]]; then
        chezmoi init --apply "$repo"
        return
    fi

    origin=$(git -C "$source_dir" config --get remote.origin.url) || die 'The chezmoi checkout has no origin.'
    case "${origin%.git}" in
        "${https%.git}"|"${ssh%.git}"|ssh://git@github.com/cheparity/dotfiles) ;;
        *) die 'The existing chezmoi checkout is not cheparity/dotfiles; leaving it unchanged.' ;;
    esac
    # Use this run's transport without changing the existing checkout's remote.
    git -C "$source_dir" -c "url.$repo.insteadOf=$origin" pull --ff-only --no-autostash origin
    chezmoi apply
}

main() {
    local kernel use_brew=1 dotfiles_transport=https
    kernel=$(uname -s)
    case "$kernel" in
        Darwin) command -v brew >/dev/null || die 'Install Homebrew and add brew to PATH first.' ;;
        Linux)
            local ID=unknown VERSION_CODENAME=
            [[ ! -r /etc/os-release ]] || . /etc/os-release
            case "$ID" in
                ubuntu) ubuntu_deps; linux_brew; dotfiles_transport=ssh ;;
                fedora) fedora_deps; linux_brew; dotfiles_transport=ssh ;;
                arch|omarchy) install_omarchy; use_brew=0 ;;
                *) die "Unsupported Linux distribution: $ID" ;;
            esac
            ;;
        *) die "Unsupported operating system: $kernel" ;;
    esac
    if [[ "$use_brew" == 1 ]]; then
        brewfile | brew bundle install --file=- --no-upgrade
        if [[ "$kernel" == Linux ]]; then install_linux_fonts; fi
    fi
    # Keep interactive prompts working even when this script is piped to bash.
    if { true </dev/tty; } 2>/dev/null; then
        sync_dotfiles "$dotfiles_transport" </dev/tty
    else
        sync_dotfiles "$dotfiles_transport" </dev/null
    fi
}

main
