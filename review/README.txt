The independent review of tsnl/snail#1055 (branch fbip): its runner, its sanitizer, its fuzzer and every case it ran.
Run from the repository root, inside nix-shell. `review/setup_main.sh` first extracts origin/main's sources to
review/main and appends reference_set.snail to its prelude, so that main can be the oracle for programs that use `set`.

Tools
  batch.py     run every case of a .cases file; flags: --main (origin/main's compiler, from main/src),
               --san (strict sanitizer), --san2 (lenient sanitizer), --64 (wasm64).
               A .cases file: `=== name` starts a case; lines before `---` are declarations, after it
               main's body. `=== name *` makes each body line a case of its own.
  run.sh       FILE...: four ways (F fbip, S fbip --san, M origin/main, MS origin/main --san); prints
               one line where all agree, PRE where the sanitizer reports the same on main, else all.
  run3.sh      FILE...: three ways (F, S = --san2, M), only the cases that differ.
  fuzz.py      SEED COUNT [set]: random expressions over texts, spans, lists, a struct.
  pick.py      FILE N...: the numbered lines of a `*` cases file as a new cases file.
  lirdump.py   CASE [substring]: LIR of the functions whose name has the substring (single-case file).
  probe.py     the older one-case harness, ROOT changed.
  main/        `git archive origin/main src tests`, plus a pure reference `Span.set` appended to
               main/src/common/prelude.snail so that main is an oracle for programs that use `set`.

Sanitizer (batch.py --san): freed blocks are never reused, are filled with 0xDE, and their first
word is a mark that @free/@retain/@last trap on; generated release functions drop a block's
contents before freeing it. --san2 fills a freed block only at the next allocation.

Findings (cases/)
  f1_lent_part_released.cases                    finding 1 (also t1, t2 lend_*, self_first_field_*, t8a #1 #6 #7 #8 #17, t17)
  f2_span_record_shared_by_copied_mention.cases  finding 2 (also t2 copied_span_*, fuzz_set_12 #39, fuzz_set_22 #40 #178 #187)
  f3_tail_call_lost_kept_block.cases             finding 3 (also t10, t11 #5 #7, t9 reuse_generic_sizes #9 #10, t18 #5-#8)
  pre_field_alias_first_operand.cases            on origin/main too (also t19 #9 #10 #14)

Coverage found sound (cases/)
  t3 t4 t9 t13   reuse: branches, two boxes, other types/sizes, generic, placement, patterns
  t5 t6 t16 t19  lending: operand orders, closures, traits, alternating patterns over tail calls, self fields
  t6 t18 t18s    destination passing: mutual, field kinds, traits, lent and memory arguments, 1M cells
  t7 t8 t8a t15  span set: structs, arrays, boxes, calls, tail calls, closures, views, counted elements, edges
  t11            tail loops of 1M turns
  t12            nullable-pointer enums
  fuzz_*         1,450 random expressions (850 without set, 600 with)
