"""pick.py FILE N...: a cases file holding only the numbered lines of a `*` cases file."""
import sys
text = open(sys.argv[1]).read()
decl, body = text.split("\n---\n")
lines = [l for l in body.splitlines() if l.strip()]
print(decl + "\n---")
for n in sys.argv[2:]:
    print(lines[int(n) - 1])
