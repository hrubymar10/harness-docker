# Run with LC_ALL=C: macOS awk is locale-aware and fails on UTF-8 in scanned
# files, and byte-wise matching is all this guard needs.
# Reject case statements while a command substitution is open. Older shell
# parsers can treat a case pattern's closing parenthesis as the end of $(...).
# This is a lexical guard, not a shell parser: quoted text and comments may
# affect its count, and it does not prove every substitution is valid syntax.
FNR == 1 { depth = 0; arithmetic = 0 }
{
  line = $0
  previous = ""
  while (length(line)) {
    if (substr(line, 1, 3) == "$((") {
      depth++
      arithmetic++
      previous = "("
      line = substr(line, 4)
    } else if (substr(line, 1, 2) == "$(") {
      depth++
      previous = "("
      line = substr(line, 3)
    } else if (substr(line, 1, 2) == "))" && arithmetic > 0) {
      depth--
      arithmetic--
      previous = ")"
      line = substr(line, 3)
    } else if (substr(line, 1, 1) == ")") {
      if (depth > 0) depth--
      previous = ")"
      line = substr(line, 2)
    } else if (line ~ /^case[[:space:]]/ && depth > 0 && (previous == "" || previous ~ /[[:space:];(|&]/)) {
      printf "%s:%d: case inside command substitution may fail on older shells\n", FILENAME, FNR > "/dev/stderr"
      failed = 1
      previous = "e"
      line = substr(line, 5)
    } else {
      previous = substr(line, 1, 1)
      line = substr(line, 2)
    }
  }
}
END { exit failed ? 1 : 0 }
