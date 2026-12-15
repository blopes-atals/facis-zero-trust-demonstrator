# shellcheck shell=bash
# How policy.sh and sa-role.sh show the errors of kubectl and calicoctl: each line as it comes, behind a mark, as a line
# in a server's message could pass for one of the script's own. Sourced by both; Bash 3.2 is enough. Needs jq.

# A jq filter: without what could start a line of its own, erase one or hide in the output.
visible='def visible: gsub("[\\p{Cc}\\p{Cf}\\p{Co}\\p{Cn}\\p{Zl}\\p{Zp}]"; "?") | gsub("(?! )\\p{Zs}"; "?");'

# put <text> <fd> <fd>: says it on the first, or on the second when nobody reads that any more
put() { { echo "$1" >&"$2" || echo "$1" >&"$3"; } 2>/dev/null || true; }

# quoting <command...>: runs it with its errors marked on stderr, or on fd 3 when nobody reads that; its status is the
# command's. A signal to the whole group ends the command, unless the caller ignores it, and not the marking; nor does a
# reader that went away, as kubectl dies of an error that nobody reads. What the command said is all shown before this
# returns. The marking ends at a line of its own, printed when the command is gone, not at the end of the pipe: a browser
# that a sign-in opened may keep that open. A prompt shows once its line ends, and of a line only the first 4000
# characters. A signal in the first moment, before the marking has set it aside, can still lose what is said after it.
quoting() {
  local end="end $RANDOM$RANDOM$RANDOM$RANDOM" ignored signal status
  ignored="$(trap -p INT TERM HUP)"
  {
    {
      # A handler that does nothing: the command does not inherit it. What the caller ignores it must go on ignoring.
      for signal in INT TERM HUP; do case "$ignored" in *"'' SIG$signal"*) ;; *) trap : "$signal" ;; esac; done
      status=0; "$@" 2>&1 >&5 3>&- 4>&- 5>&- || status=$?; echo "$end"; exit "$status"
    } 2>/dev/null | {
      trap '' INT TERM HUP PIPE
      jq -Rrn --unbuffered --arg end "$end" "$visible"'
        def shown: if length > 4000 then (.[:4000] | visible) + " [cut]" else visible end;
        label $done | inputs
        | if endswith($end) then (rtrimstr($end) | select(. != "") | shown), break $done else shown end' 2>/dev/null |
        while IFS= read -r line; do put "      | $line" 4 3; done
    } 4>&2 5>&-
    return "${PIPESTATUS[0]}"
  } 5>&1
}
