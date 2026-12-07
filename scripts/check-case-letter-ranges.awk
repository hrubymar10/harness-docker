# Run with LC_ALL=C. Reject a letter range ([a-z], [A-Z], [a-f] ...) in a case
# pattern: under some locale collations (macOS bash 3.2) a range matches letters
# of the other case. Spell the set out instead, e.g. [abcdefghijklmnopqrstuvwxyz].
# A lexical guard: it looks at lines inside `case ... in` ... `esac` whose text
# before the first `)` has a bracket expression with a letter range.
FNR == 1 { in_case = 0 }
{
  line = $0
  sub(/^[[:space:]]+/, "", line)
  if (line ~ /^#/) next
  has_esac = (line ~ /(^|[;[:space:]])esac([[:space:];)]|$)/)
  if (line ~ /^case[[:space:]].*[[:space:]]in([[:space:]]|$)/) { in_case = !has_esac; next }
  if (has_esac) { in_case = 0; next }
  if (!in_case) next
  split(line, parts, ")")
  if (parts[1] ~ /\[[^]]*[A-Za-z]-[A-Za-z][^]]*\]/) {
    printf "%s:%d: letter range in a case pattern: %s\n", FILENAME, FNR, parts[1] > "/dev/stderr"
    bad = 1
  }
}
END { exit bad }
