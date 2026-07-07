# zsh-autofix: when a command fails, suggests a fix based on its actual
# stderr. stderr is redirected to a plain file during the command (a simple,
# synchronous redirect - no tee, no background process, no job-control noise)
# and re-printed when the command finishes, so you still see it. On a non-zero
# exit the captured stderr is sent to a local Ollama model, and the suggested
# fix is shown as ghost-text. Accept with -> or Tab.
#
# Note: stderr is shown when the command finishes, not streamed live - so
# tools that animate progress on stderr (git clone, npm install) batch it to
# the end. Interactive/prompt commands (sudo, ssh) must stay in the denylist
# so their stderr prompts pass through untouched.

(( ! ${+ZSH_AUTOFIX_MODEL} )) &&
    typeset -g ZSH_AUTOFIX_MODEL='deepseek-v4-flash:cloud'

(( ! ${+ZSH_AUTOFIX_TIMEOUT} )) &&
    typeset -g ZSH_AUTOFIX_TIMEOUT=6

# Whether the model is allowed to use extended "thinking"/reasoning before
# answering. Hybrid-reasoning models (e.g. deepseek-v4-flash) are much slower
# with this on - disabled by default since this runs after every failure and
# latency matters. Models that don't support thinking just ignore the field.
(( ! ${+ZSH_AUTOFIX_THINK} )) &&
    typeset -g ZSH_AUTOFIX_THINK=false

(( ! ${+ZSH_AUTOFIX_DEBUG} )) &&
    typeset -g ZSH_AUTOFIX_DEBUG=false

(( ! ${+ZSH_AUTOFIX_ENABLED} )) &&
    typeset -g ZSH_AUTOFIX_ENABLED=true

(( ! ${+ZSH_AUTOFIX_CAPTURE_ENABLED} )) &&
    typeset -g ZSH_AUTOFIX_CAPTURE_ENABLED=true

# The terminal device, captured once at load while fd 0 is still the pristine
# tty. Restore reopens stderr directly to this path instead of saving/restoring
# an fd number - saved fds collide with oh-my-zsh's async worker fds, which
# clobbers the saved terminal and makes errors vanish after the first prompt.
typeset -g _ZSH_AUTOFIX_TTY="${$(tty 2>/dev/null):-}"

# Only suggest after a command that failed (non-zero exit). This is where a
# fix suggestion is actually useful; successful commands rarely have a clear
# single follow-up. Set to false to suggest after every command.
(( ! ${+ZSH_AUTOFIX_ON_ERROR_ONLY} )) &&
    typeset -g ZSH_AUTOFIX_ON_ERROR_ONLY=true

(( ! ${+ZSH_AUTOFIX_OUTPUT_MAX_LINES} )) &&
    typeset -g ZSH_AUTOFIX_OUTPUT_MAX_LINES=50

# Commands skipped for stderr capture: redirecting stderr to a file hides
# prompts that programs write there (sudo/ssh passwords) and batches live
# progress to the end. These pass through untouched. Extend via
# ZSH_AUTOFIX_OUTPUT_DENYLIST="existing list plus-more" in .zshrc.
(( ! ${+ZSH_AUTOFIX_OUTPUT_DENYLIST} )) &&
    typeset -g ZSH_AUTOFIX_OUTPUT_DENYLIST="vim vi nvim emacs emacsclient nano pico micro joe \
        less more man watch top htop btop glances ncdu ranger mc \
        ssh mosh telnet ftp sftp sudo su \
        tmux screen \
        mysql psql sqlite3 redis-cli mongo mongosh \
        python python3 node irb ipython R ghci \
        fzf lazygit lazydocker tig gitui k9s crontab \
        vercel netlify heroku wrangler railway supabase flyctl doctl expo eas ngrok \
        aws gcloud az terraform pulumi ansible-playbook"

read -r -d '' _ZSH_AUTOFIX_SYSTEM_PROMPT <<- 'EOM'
A shell command just failed with a non-zero exit code. Given the command and
its actual error output, suggest a single command that fixes the problem or
is the most likely correct next step.

Rules:
- Respond with ONLY the suggested command, nothing else.
- Do not explain, do not add comments, do not use markdown formatting.
- Base the fix on the actual error output (e.g. a typo'd path, a missing
  flag, a wrong subcommand, a missing dependency to install).
- If no reasonable fix exists, respond with an empty string.
- Keep it a single line, runnable as-is.
EOM

function _zsh_autofix_log() {
    [[ "$ZSH_AUTOFIX_DEBUG" == 'true' ]] && \
        echo "$(date '+%H:%M:%S') $1" >> /tmp/zsh-autofix.log
}

function _zsh_autofix_should_skip_capture() {
    local cmd="$1"
    # Must assign to an array variable before indexing - `${${(z)cmd}[1]}`
    # silently collapses to character-indexing (first_word="i" for "ipython")
    # when cmd is a single word with no arguments, since the (z)-split result
    # isn't forced into array context in that nested form. This let every
    # single-word denylisted command (ipython, vim, ssh, top, ...) slip past
    # the denylist and get its stderr captured for its whole session.
    local -a _words
    _words=("${(z)cmd}")
    local first_word="${_words[1]}"
    [[ -z "$first_word" ]] && return 0

    local -a denylist
    denylist=(${=ZSH_AUTOFIX_OUTPUT_DENYLIST})
    (( ${denylist[(Ie)$first_word]} )) && return 0

    [[ "$cmd" == *' -it'* || "$cmd" == *' -ti'* ]] && return 0

    return 1
}

# Redirects just this command's stderr to a plain file (synchronous, no tee,
# no background process). stdout is untouched, so interactive programs and
# live output work normally. stderr is re-printed in restore.
function _zsh_autofix_preexec() {
    _ZSH_AUTOFIX_LAST_CMD="$1"
    _ZSH_AUTOFIX_ERR_FILE=""
    _ZSH_AUTOFIX_CAPTURING=false

    [[ "$ZSH_AUTOFIX_CAPTURE_ENABLED" != 'true' ]] && return
    [[ -c "$_ZSH_AUTOFIX_TTY" ]] || { _zsh_autofix_log "capture skipped: no tty"; return }

    if _zsh_autofix_should_skip_capture "$1"; then
        _zsh_autofix_log "capture skipped (denylist/interactive): $1"
        return
    fi

    local errfile="/tmp/zsh-autofix-stderr-$$.log"
    : > "$errfile"

    exec 2>"$errfile"

    _ZSH_AUTOFIX_ERR_FILE="$errfile"
    _ZSH_AUTOFIX_CAPTURING=true
}

# Must run before any other precmd hook - fd 2 stays pointed at the file until
# this reopens it to the real terminal, right as the command finishes. Then
# re-print the captured stderr so it's still visible (it was hidden during the
# command). Reopening the tty device avoids saved-fd collisions with omz async.
function _zsh_autofix_restore_fds() {
    [[ "$_ZSH_AUTOFIX_CAPTURING" == 'true' ]] || return
    exec 2>"$_ZSH_AUTOFIX_TTY"
    [[ -s "$_ZSH_AUTOFIX_ERR_FILE" ]] && cat "$_ZSH_AUTOFIX_ERR_FILE" >&2
    _ZSH_AUTOFIX_CAPTURING=false
}

# Drops any in-flight request from a previous prompt - only the latest
# context matters, and this frees the fd/fifo so nothing leaks.
function _zsh_autofix_cancel() {
    if [[ -n "$_ZSH_AUTOFIX_FD" ]]; then
        zle -F "$_ZSH_AUTOFIX_FD" 2>/dev/null
        exec {_ZSH_AUTOFIX_FD}<&- 2>/dev/null
        unset _ZSH_AUTOFIX_FD
    fi
    [[ -n "$_ZSH_AUTOFIX_FIFO" ]] && rm -f "$_ZSH_AUTOFIX_FIFO" 2>/dev/null
    unset _ZSH_AUTOFIX_FIFO
}

# Called by zle's event loop once the background curl call's fifo has data -
# runs while the shell is idle waiting for keystrokes, never blocking input.
function _zsh_autofix_handler() {
    local fd=$1
    local response
    response=$(cat <&$fd 2>/dev/null)

    zle -F "$fd" 2>/dev/null
    exec {fd}<&- 2>/dev/null
    [[ "$_ZSH_AUTOFIX_FD" == "$fd" ]] && unset _ZSH_AUTOFIX_FD
    [[ -n "$_ZSH_AUTOFIX_FIFO" ]] && rm -f "$_ZSH_AUTOFIX_FIFO" 2>/dev/null
    unset _ZSH_AUTOFIX_FIFO

    _zsh_autofix_log "async response: ${response}"

    if [[ -z "$response" ]]; then
        _zsh_autofix_log "skip: empty async response (timeout or curl error)"
        return
    fi

    local suggestion
    suggestion=$(echo "$response" | jq -r '.response // empty' 2>/dev/null)
    suggestion=$(echo "$suggestion" | sed "s/^[[:space:]]*//;s/[[:space:]]*$//" | head -1)

    if [[ -z "$suggestion" ]]; then
        _zsh_autofix_log "skip: empty/unparsed suggestion"
        return
    fi

    if [[ -n "$BUFFER" ]]; then
        _zsh_autofix_log "dropped: buffer no longer empty (${BUFFER})"
        return
    fi

    POSTDISPLAY="$suggestion"
    zle -R
    _zsh_autofix_log "applied: ${suggestion}"
}

function _zsh_autofix_suggest() {
    local last_exit=$?

    _zsh_autofix_cancel

    [[ "$ZSH_AUTOFIX_ENABLED" != 'true' ]] && { _zsh_autofix_log "skip: disabled"; return }
    [[ "$ZSH_AUTOFIX_ON_ERROR_ONLY" == 'true' && "$last_exit" -eq 0 ]] && return
    [[ -n "$BUFFER" ]] && { _zsh_autofix_log "skip: buffer not empty ($BUFFER)"; return }
    [[ -z "$_ZSH_AUTOFIX_LAST_CMD" ]] && { _zsh_autofix_log "skip: no last command"; return }
    command -v curl >/dev/null 2>&1 || { _zsh_autofix_log "skip: curl missing"; return }
    command -v jq >/dev/null 2>&1 || { _zsh_autofix_log "skip: jq missing"; return }

    local last_output="(not captured - interactive command or capture disabled)"
    if [[ -n "$_ZSH_AUTOFIX_ERR_FILE" && -f "$_ZSH_AUTOFIX_ERR_FILE" ]]; then
        last_output=$(tail -n "$ZSH_AUTOFIX_OUTPUT_MAX_LINES" "$_ZSH_AUTOFIX_ERR_FILE" 2>/dev/null)
        [[ -z "$last_output" ]] && last_output="(no stderr output)"
    fi

    local git_info=""
    if git rev-parse --is-inside-work-tree &>/dev/null; then
        local branch git_status
        branch=$(git branch --show-current 2>/dev/null)
        git_status=$(git status --short 2>/dev/null)
        git_info="Git branch: ${branch}. Git status:
${git_status}"
    fi

    local context="Current directory: $(pwd)
${git_info}
Last command: ${_ZSH_AUTOFIX_LAST_CMD}
Last exit code: ${last_exit}
Last command stderr:
${last_output}"

    local prompt="${_ZSH_AUTOFIX_SYSTEM_PROMPT}

Context:
${context}

Predicted next command:"

    local data
    data=$(jq -n --arg model "$ZSH_AUTOFIX_MODEL" --arg prompt "$prompt" \
        --argjson think "$ZSH_AUTOFIX_THINK" \
        '{model: $model, prompt: $prompt, stream: false, think: $think}')

    _zsh_autofix_log "request: ${data}"

    local fifo="/tmp/zsh-autofix-$$-${RANDOM}.fifo"
    rm -f "$fifo"
    mkfifo "$fifo" 2>/dev/null || { _zsh_autofix_log "skip: mkfifo failed"; return }

    {
        curl --silent --max-time "$ZSH_AUTOFIX_TIMEOUT" \
            http://localhost:11434/api/generate \
            -H "Content-Type: application/json" \
            -d "$data" > "$fifo" 2>/dev/null
    } &!

    # sysopen -o cloexec (not plain `exec {fd}<`) so this fd is NOT inherited
    # by whatever command runs next - without cloexec, a program launched
    # while a suggestion is still in flight (e.g. right after a failed
    # command) would inherit this open pipe, which can confuse fd-sensitive
    # event loops (this is how it broke ipython's prompt_toolkit).
    zmodload zsh/system
    integer fd
    sysopen -r -o cloexec -u fd "$fifo"
    typeset -g _ZSH_AUTOFIX_FD=$fd
    typeset -g _ZSH_AUTOFIX_FIFO="$fifo"
    zle -F -w "$fd" _zsh_autofix_handler
    _zsh_autofix_log "dispatched async request fd=${fd} fifo=${fifo}"
}

autoload -Uz add-zsh-hook
add-zsh-hook preexec _zsh_autofix_preexec
add-zsh-hook precmd _zsh_autofix_suggest

# Restore-fds must run first among precmd hooks, before any other plugin's
# precmd (git prompt, autosuggestions, etc.) - prepend rather than append.
precmd_functions=(_zsh_autofix_restore_fds $precmd_functions)

# -w handlers must be pre-registered as a widget, otherwise the fd callback
# runs without zle facilities and POSTDISPLAY/zle -R silently have no effect.
zle -N _zsh_autofix_handler
