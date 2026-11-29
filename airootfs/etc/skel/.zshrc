# Select truecolor only when the terminal advertises support; keep the Linux
# console on its 16-color VGA palette.
case "${TERM-}" in
    linux|dumb|vt100)
        STARSHIP_CONFIG="$HOME/.config/starship-vga.toml"
        ;;
    *-direct|xterm-kitty|wezterm)
        STARSHIP_CONFIG="$HOME/.config/starship.toml"
        ;;
    *)
        case "${COLORTERM:l}" in
            truecolor|24bit)
                STARSHIP_CONFIG="$HOME/.config/starship.toml"
                ;;
            *)
                STARSHIP_CONFIG="$HOME/.config/starship-vga.toml"
                ;;
        esac
        ;;
esac
export STARSHIP_CONFIG

eval "$(starship init zsh)"

# Add one blank line before every prompt after the initial prompt, including
# after an empty Enter.
_celos_prompt_seen=0
_celos_blank_before_prompt() {
    local last_status=$?
    if (( _celos_prompt_seen )); then
        print
    else
        _celos_prompt_seen=1
    fi
    return $last_status
}
autoload -Uz add-zsh-hook
add-zsh-hook precmd _celos_blank_before_prompt
