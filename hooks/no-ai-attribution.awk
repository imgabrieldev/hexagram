# no-ai-attribution.awk — the half of no-ai-attribution.sh that reads shell.
#
# stdin:              the command the Bash tool is about to run
# ENVIRON["HOOK_CWD"]: the directory it runs in
#
# Exits 10 and prints the offending line when a `git commit` in the command would write a message
# that carries AI attribution, and 0 otherwise. Any other status means this program failed, and the
# caller treats that as a check that did not run.
#
# Why a lexer: the marker and the words "git commit" both turn up in text that is not a commit. A
# pull request body quotes them, a heredoc fed to python3 prints them, a commit is chained to a
# `gh pr create` that carries the marker. Grepping the whole command blocked all three. So this
# reads just enough shell to know which words are a command and which are data: quotes, $(...),
# backticks, heredocs, the control operators and redirections. Each simple command becomes a list
# of words, and only a command whose program is git and whose subcommand is commit has its message
# read: -m/--message and --trailer, -F/--file (a file written earlier in the same call, else the
# file on disk), and for -F - its stdin (heredoc, here-string, `<` file, the commands piped in).
#
# Not read: a commit inside $(...), backticks or `sh -c`, a git alias, a message file named through
# a variable. The commit-msg hook is the real guard; this net only has to catch what Claude types.
#
# POSIX awk only. macOS ships the one-true-awk, whose substr() measures the whole string on every
# call, so the cursor walks one line at a time instead of one big string.

BEGIN {
  OP = "\001"            # prefixes an operator token, so a quoted ">" stays a word
  NL = 0
  while ((getline line) > 0) L[++NL] = line
  CUR = ENVIRON["HOOK_CWD"]
  lex()
  for (c = 1; c <= NC; c++) inspect(c)
  exit 0
}

# ---------------------------------------------------------------- cursor

function goto_line(k) { li = k; ci = 1; ln = L[li]; ll = length(ln) }

# The current character, "\n" past the end of a line, "" past the end of the command.
function ch() {
  if (li > NL) return ""
  return ci > ll ? "\n" : substr(ln, ci, 1)
}

# The character k places ahead on the current line.
function at(k,   j) {
  j = ci + k
  return j <= ll ? substr(ln, j, 1) : (j == ll + 1 ? "\n" : "")
}

function adv() { if (ci > ll) goto_line(li + 1); else ci++ }

# ---------------------------------------------------------------- lexer

function lex(   c, w) {
  goto_line(1)
  NC = 0
  new_cmd(0)
  PN[0] = 0
  while ((c = ch()) != "") {
    if (c == " " || c == "\t") adv()
    else if (c == "\\" && at(1) == "\n") { adv(); adv() }
    else if (c == "\n") { if (PN[0]) newline(0); else adv(); new_cmd(0) }
    else if (c == "#") ci = ll + 1
    else if (c == "|") {
      adv()
      if (ch() == "|") { adv(); new_cmd(0) }
      else { if (ch() == "&") adv(); new_cmd(1) }
    }
    else if (c == "&") {
      adv()
      if (ch() == "&") { adv(); new_cmd(0) }
      else if (ch() == ">") { adv(); if (ch() == ">") adv(); add_word(OP ">") }
      else new_cmd(0)
    }
    else if (c == ";" || c == "(" || c == ")") { adv(); new_cmd(0) }
    else if (c == "<" || c == ">") redirect()
    else {
      w = read_word(0)
      if (w ~ /^[0-9]+$/ && (ch() == "<" || ch() == ">")) continue   # a file descriptor
      add_word(w)
    }
  }
}

# A command starts after each control operator. `piped` says its stdin is the previous command.
function new_cmd(piped) {
  if (NC && NW[NC] == 0) { if (piped) PIPED[NC] = 1; return }
  NC++; NW[NC] = 0; HD[NC] = ""; PIPED[NC] = piped
}

function add_word(w) { W[NC, ++NW[NC]] = w }

function opname(w) { return substr(w, 1, 1) == OP ? substr(w, 2) : "" }

function redirect(   c, op, k) {
  c = ch(); adv(); op = c
  if (c == "<" && ch() == "<") {
    adv()
    if (ch() == "<") { adv(); add_word(OP "<<<"); return }
    k = ++PN[0]
    PSTRIP[0, k] = (ch() == "-")
    if (PSTRIP[0, k]) adv()
    PDELIM[0, k] = read_delim()
    POWNER[k] = NC
    return
  }
  if (ch() ~ /[>|&]/) { op = op ch(); adv() }
  add_word(OP op)
}

# The word after << or <<-, quotes removed: the line that ends the heredoc.
function read_delim(   d, c, q) {
  while (ch() == " " || ch() == "\t") adv()
  d = ""
  while ((c = ch()) != "" && c !~ /[ \t\n;&|<>()]/) {
    if (c == "'" || c == "\"") {
      q = c; adv()
      while ((c = ch()) != "" && c != q) { d = d c; adv() }
      adv()
    } else {
      if (c == "\\") adv()
      d = d ch(); adv()
    }
  }
  return d
}

# At a newline with heredocs pending at nesting level d: step past it and consume every pending
# body. Top-level bodies belong to the command that opened them. Returns the raw text consumed, for
# a $(...) that keeps its own.
function newline(d,   k, body, raw, line) {
  raw = "\n"
  goto_line(li + 1)
  for (k = 1; k <= PN[d]; k++) {
    body = ""
    while (li <= NL) {
      line = L[li]; goto_line(li + 1)
      if (PSTRIP[d, k]) sub(/^\t+/, "", line)
      if (line == PDELIM[d, k]) break
      body = body line "\n"
    }
    if (d == 0) HD[POWNER[k]] = HD[POWNER[k]] body
    raw = raw body PDELIM[d, k] "\n"
  }
  PN[d] = 0
  return raw
}

# One word with its quotes removed. $(...), backticks and ${...} stay as written, so the heredoc
# inside `-m "$(cat <<'EOF' ...)"` is still there, line by line, to be read as the message.
function read_word(d,   v, c) {
  v = ""
  while ((c = ch()) != "" && c !~ /[ \t\n;&|<>()]/) {
    if (c == "\\") { adv(); if (ch() != "\n") v = v ch(); adv() }
    else if (c == "'") { adv(); v = v read_until("'") }
    else if (c == "\"") { adv(); v = v read_dquote(d) }
    else if (c == "$" && at(1) == "'") { adv(); adv(); v = v read_ansi() }
    else if (c == "$" && at(1) == "(") v = v read_subst(d + 1)
    else if (c == "$" && at(1) == "{") v = v read_braces()
    else if (c == "`") v = v read_backticks()
    else { v = v c; adv() }
  }
  return v
}

# Up to the closing q, a line at a time: a quoted string can be a whole file.
function read_until(q,   v, p) {
  v = ""
  while (li <= NL) {
    p = index(substr(ln, ci), q)
    if (p) { v = v substr(ln, ci, p - 1); ci += p; return v }
    v = v substr(ln, ci) "\n"
    goto_line(li + 1)
  }
  return v
}

# $'...' keeps its escapes as written; the check reads a literal \n as a line break.
function read_ansi(   v, c) {
  v = ""
  while ((c = ch()) != "" && c != "'") {
    if (c == "\\") { v = v c; adv() }
    v = v ch(); adv()
  }
  adv()
  return v
}

function read_dquote(d,   v, c, rest) {
  v = ""
  while ((c = ch()) != "" && c != "\"") {
    if (c == "\\") {
      adv(); c = ch()
      if (c == "\n") { adv(); continue }
      if (c !~ /[$`"\\]/) v = v "\\"
      v = v c; adv()
    }
    else if (c == "$" && at(1) == "(") v = v read_subst(d + 1)
    else if (c == "$" && at(1) == "{") v = v read_braces()
    else if (c == "`") v = v read_backticks()
    else if (c == "$" || c == "\n") { v = v c; adv() }
    else {
      # A run of plain characters in one step, up to the next one that means something here.
      rest = substr(ln, ci)
      if (match(rest, /["\\$`]/)) { v = v substr(rest, 1, RSTART - 1); ci += RSTART - 1 }
      else { v = v rest; ci = ll + 1 }
    }
  }
  adv()
  return v
}

# $(...) as written, from the $ to its matching paren. Its heredocs are pending at level d, so a
# quote or a paren inside a body cannot end it early.
function read_subst(d,   v, c, depth, k) {
  adv(); adv()
  v = "$("; depth = 1
  PN[d] = 0
  while ((c = ch()) != "") {
    if (c == "\n" && PN[d]) v = v newline(d)
    else if (c == "'") { adv(); v = v "'" read_until("'") "'" }
    else if (c == "\"") { adv(); v = v "\"" read_dquote(d) "\"" }
    else if (c == "\\") { v = v c; adv(); v = v ch(); adv() }
    else if (c == "$" && at(1) == "(") v = v read_subst(d + 1)
    else if (c == "`") v = v read_backticks()
    else if (c == "<" && at(1) == "<" && at(2) == "<") { v = v "<<<"; adv(); adv(); adv() }
    else if (c == "<" && at(1) == "<") {
      adv(); adv()
      k = ++PN[d]
      PSTRIP[d, k] = (ch() == "-")
      if (PSTRIP[d, k]) adv()
      PDELIM[d, k] = read_delim()
      v = v "<<" PDELIM[d, k]
    }
    else {
      if (c == "(") depth++
      else if (c == ")" && --depth == 0) { adv(); return v ")" }
      v = v c; adv()
    }
  }
  return v
}

function read_backticks(   v, c) {
  v = "`"; adv()
  while ((c = ch()) != "" && c != "`") {
    if (c == "\\") { v = v c; adv() }
    v = v ch(); adv()
  }
  adv()
  return v "`"
}

function read_braces(   v, c, depth) {
  v = ""; depth = 0
  while ((c = ch()) != "") {
    v = v c; adv()
    if (c == "{") depth++
    else if (c == "}" && --depth == 0) break
  }
  return v
}

# ---------------------------------------------------------------- commands

function inspect(c,   i, prog, op, j) {
  i = 1
  while (i <= NW[c]) {
    if (opname(W[c, i]) != "") i += 2
    else if (W[c, i] ~ /^[A-Za-z_][A-Za-z0-9_]*=/) i++
    else if (W[c, i] ~ /^(!|\{|if|then|else|elif|do|while|until|command|env|exec|nohup|time)$/) i++
    else break
  }
  prog = W[c, i]
  sub(/.*\//, "", prog)
  if (prog == "git") {
    j = git_subcommand(c, i)
    if (W[c, j] == "commit") check(commit_message(c, j + 1))
  }
  # What this command writes, for a later `-F` in the same call to find.
  for (j = 1; j < NW[c]; j++) {
    op = opname(W[c, j])
    if (op == ">" || op == ">>" || op == ">|") WRITTEN[resolve(CUR, W[c, j + 1])] = text_of(c)
  }
}

# The index of git's subcommand, past the global options. -C moves the directory the message
# file is read from, as it moves git.
function git_subcommand(c, i) {
  GITDIR = CUR
  for (i++; i <= NW[c]; i++) {
    if (W[c, i] == "-C") GITDIR = resolve(GITDIR, W[c, ++i])
    else if (W[c, i] ~ /^(-c|--git-dir|--work-tree|--namespace|--config-env)$/) i++
    else if (W[c, i] !~ /^-/) return i
  }
  return i
}

# Every source of the message git would write, joined.
function commit_message(c, j,   msg, w, opt, k, val) {
  msg = ""
  for (; j <= NW[c]; j++) {
    w = W[c, j]
    if (opname(w) != "") { j++; continue }
    if (w == "--") break
    if (w ~ /^--(message|trailer)=/) msg = msg substr(w, index(w, "=") + 1) "\n"
    else if (w == "--message" || w == "--trailer") msg = msg W[c, ++j] "\n"
    else if (w ~ /^--file=/) msg = msg file_text(substr(w, 8), c)
    else if (w == "--file") msg = msg file_text(W[c, ++j], c)
    else if (w ~ /^-[^-]/) {
      # A cluster of short options: -am <msg>, -m<msg>, -F <file>. The first one that takes a
      # value takes the rest of the cluster, or the next word.
      for (k = 2; k <= length(w); k++) {
        opt = substr(w, k, 1)
        if (opt ~ /[mFcCt]/) {
          val = substr(w, k + 1)
          if (val == "") val = W[c, ++j]
          if (opt == "m") msg = msg val "\n"
          else if (opt == "F") msg = msg file_text(val, c)
          break
        }
        if (opt ~ /[uS]/) break
      }
    }
  }
  return msg
}

# The text behind `-F path`: stdin for "-", else what this call wrote there, else the file on disk.
function file_text(path, c,   key) {
  if (path == "-") return stdin_of(c)
  key = resolve(GITDIR, path)
  return (key in WRITTEN) ? WRITTEN[key] : slurp(key)
}

# Everything a command could print: its words, each on a line and all on one, and its stdin.
function text_of(c,   j, t, line, w) {
  t = ""; line = ""
  for (j = 2; j <= NW[c]; j++) {
    w = W[c, j]
    if (opname(w) != "") { j++; continue }
    t = t w "\n"
    line = line (line == "" ? "" : " ") w
  }
  return line "\n" t stdin_of(c)
}

function stdin_of(c,   j, t, op) {
  t = HD[c]
  for (j = 1; j < NW[c]; j++) {
    op = opname(W[c, j])
    if (op == "<<<") t = t W[c, j + 1] "\n"
    else if (op == "<") t = t slurp(resolve(CUR, W[c, j + 1]))
  }
  if (PIPED[c] && c > 1) t = t text_of(c - 1)
  return t
}

function resolve(base, p) {
  if (substr(p, 1, 1) != "/") p = base "/" p
  while (gsub(/\/\.\//, "/", p)) ;
  gsub(/\/+/, "/", p)
  return p
}

# A regular file only: a FIFO or a tty named as the message would block the hook.
function slurp(path,   t, line) {
  if (system("test -f " shell_quote(path) " && test -r " shell_quote(path)) != 0) return ""
  t = ""
  while ((getline line < path) > 0) t = t line "\n"
  close(path)
  return t
}

function shell_quote(s) {
  gsub(/'/, "'\\''", s)
  return "'" s "'"
}

# ---------------------------------------------------------------- markers

# Line by line, so a body that mentions a marker mid-sentence is not a marker. The co-author
# trailer counts with an Anthropic address, or naming Claude with no address at all; a human
# called Claude has an address of their own.
function check(msg,   lines, n, k, low) {
  gsub(/\\n/, "\n", msg)
  n = split(msg, lines, "\n")
  for (k = 1; k <= n; k++) {
    low = tolower(lines[k])
    if (low ~ /^[ \t]*co-authored-by:.*<(noreply|claude)@anthropic\.com>/ ||
        low ~ /^[ \t]*co-authored-by:[ \t]*claude([^a-z0-9<][^<]*)?$/ ||
        low ~ /^[^a-z]*generated with \[?claude code/) {
      print lines[k]
      exit 10
    }
  }
}
