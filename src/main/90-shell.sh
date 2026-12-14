# --- --shell ------------------------------------------------------------------------------
if [[ $MODE == shell ]]; then
  add_display
  add_downloads
  # Commands you type here are the system's: home/.local/bin (app-writable)
  # comes last. (The app's own PATH, set in build_args, is unchanged.)
  args+=(--setenv PATH "$SYS_PATH:$HOME/.local/bin")
  # The system's tools read their settings from $HOME, which the app can write,
  # and some settings run commands. These make the common ones ignore them:
  # python's user site-packages (.pth files run code), git's ~/.gitconfig
  # (core.pager, core.fsmonitor, aliases ...; a repository's own .git/config
  # still counts), less's lesskey file (it can set LESSOPEN, a command), vim's
  # and neovim's vimrc and plugin folders, readline's ~/.inputrc (key macros).
  # Shell history isn't saved: the app could read it.
  # shellcheck disable=SC2016  # $VIM and $VIMRUNTIME are expanded by vim
  args+=(--setenv PYTHONNOUSERSITE 1
         --setenv GIT_CONFIG_GLOBAL /dev/null
         --setenv LESSKEYIN /dev/null --setenv LESSKEY /dev/null --setenv LESSHISTFILE -
         --setenv VIMINIT 'set nocompatible | set runtimepath=$VIM/vimfiles,$VIMRUNTIME,$VIM/vimfiles/after packpath=$VIM/vimfiles,$VIMRUNTIME'
         --setenv INPUTRC /etc/inputrc
         --setenv HISTFILE /dev/null)
  # --noprofile --norc: home/ is app-writable, so its dotfiles are never run.
  if [[ $# -eq 0 && -t 0 && -t 1 ]]; then
    if [[ -x /usr/bin/script ]]; then
      echo "sandbox: shell inside a $LABEL sandbox (\$HOME = $SBX_HOME). 'exit' to leave." >&2
      # script(1) gives the shell its own pseudo-terminal inside the sandbox,
      # so job control and Ctrl-C work despite --new-session.
      rc=0
      run_in_sandbox /usr/bin/script -qefc \
        'PS1="[sandbox] \w \\\$ " exec /bin/bash --noprofile --norc -i' /dev/null || rc=$?
      exit "$rc"
    fi
    echo "sandbox: 'script' (util-linux) not found; shell has no job control" >&2
  fi
  rc=0
  run_in_sandbox /bin/bash --noprofile --norc "$@" || rc=$?
  exit "$rc"
fi

