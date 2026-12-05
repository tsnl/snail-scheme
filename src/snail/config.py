"""Switches for whoever works on the compiler. Each is off as it ships."""

__all__ = ["SANITIZE"]


#
# Public API
#

# Emit a runtime that traps on a use of a freed block. A freed block is filled
# with 0xDE, marked in its first word and never handed out again; counting it,
# giving up an owner of it or freeing it a second time traps. A program then
# shows a read of freed memory as a trap or as garbage, where the plain
# runtime, which reuses a block as soon as it is freed, often prints what was
# there before.
SANITIZE = False
