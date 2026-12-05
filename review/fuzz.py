"""fuzz.py SEED COUNT [set] > file.cases: random expressions over texts, spans, lists and a struct,
each a case of its own (`*` mode of batch.py). With `set`, spans are also set."""
import random, sys

seed, count = int(sys.argv[1]), int(sys.argv[2])
with_set = len(sys.argv) > 3
rng = random.Random(seed)

DECLS = """\
enum List = Nil | Cons { head: Text, tail: &List }
struct W { n: Int32, v: Span<Text>, t: Text }
struct M
impl M =
    def mk(n: USize, tag: Int32) -> Span<Text> = Span<Text>.make(n, |i| fmt("{}s{}", tag, i))
    def all(xs: Span<Text>, i: USize, acc: Text) -> Text = if i == xs.len() then acc else M.all(xs, i + 1, acc.concat(xs[i]))
    def cat(a: Text, b: Text) -> Text = a.concat(b)
    def idt(a: Text) -> Text = a
    def ids(a: Span<Text>) -> Span<Text> = a
    def pick(c: Bool, a: Span<Text>, b: Span<Text>) -> Span<Text> = if c then a else b
    def pickt(c: Bool, a: Text, b: Text) -> Text = if c then b else a
    def first(a: Span<Text>) -> Text = a[0]
    def eqt(a: Text, b: Text) -> Bool = a.utf8().len() == b.utf8().len()
    def w(v: Span<Text>, t: Text) -> W = W { n = 1, v = v, t = t }
    def wv(w: W) -> Span<Text> = w.v
    def wt(w: W) -> Text = w.t
    def cons(h: Text, t: &List) -> &List = &List.Cons { head = h, tail = t }
    def lcat(xs: &List, acc: Text) -> Text =
        match xs with
        | List.Nil -> acc
        | List.Cons { head, tail } -> M.lcat(tail, acc.concat(head))
    def lmap(xs: &List, x: Text) -> &List =
        match xs with
        | List.Nil -> &List.Nil
        | List.Cons { head, tail } -> &List.Cons { head = head.concat(x), tail = M.lmap(tail, x) }
    def ltail(xs: &List) -> &List =
        match xs with
        | List.Nil -> &List.Nil
        | List.Cons { head = _, tail } -> tail
SETS
"""
SETS = "    def sets(a: Span<Text>, x: Text) -> Span<Text> = a.set(0, x)"

fresh = [0]


def name(prefix):
    fresh[0] += 1
    return f"{prefix}{fresh[0]}"


def pick_var(env, type_):
    names = [n for n, t in env if t == type_]
    return rng.choice(names) if names else None


def gen(type_, env, depth):
    var = pick_var(env, type_)
    if var and (depth <= 0 or rng.random() < 0.3):
        return var
    if depth <= 0:
        return {"T": '"k"', "S": "M.mk(2, 9)", "L": "&List.Nil", "W": 'M.w(M.mk(2, 8), "q")', "B": "true"}[type_]
    d = depth - 1
    g = lambda t: gen(t, env, d)
    if type_ == "T":
        forms = [
            lambda: f"M.cat({g('T')}, {g('T')})",
            lambda: f"M.idt({g('T')})",
            lambda: f"({g('T')}).concat({g('T')})",
            lambda: f'fmt("{{}}{{}}", {g("T")}, {g("T")})',
            lambda: f"M.first({g('S')})",
            lambda: f"({g('S')})[{rng.choice('01')}]",
            lambda: f'M.all({g("S")}, 0, "")',
            lambda: f"(if {g('B')} then {g('T')} else {g('T')})",
            lambda: let("T", "T", env, d),
            lambda: let("S", "T", env, d),
            lambda: let("L", "T", env, d),
            lambda: f"M.wt({g('W')})",
            lambda: f"({g('W')}).t",
            lambda: f"M.lcat({g('L')}, {g('T')})",
            lambda: f"M.pickt({g('B')}, {g('T')}, {g('T')})",
            lambda: match("T", env, d),
            lambda: closure("T", env, d),
        ]
    elif type_ == "S":
        forms = [
            lambda: f"M.ids({g('S')})",
            lambda: f"M.pick({g('B')}, {g('S')}, {g('S')})",
            lambda: f"(if {g('B')} then {g('S')} else {g('S')})",
            lambda: let("S", "S", env, d),
            lambda: let("T", "S", env, d),
            lambda: f"({g('S')}).subspan(0, 2)",
            lambda: f"M.wv({g('W')})",
            lambda: f"({g('W')}).v",
            lambda: make(env, d),
        ]
        if with_set:
            forms += [
                lambda: f"({g('S')}).set({rng.choice('01')}, {g('T')})",
                lambda: f"M.sets({g('S')}, {g('T')})",
                lambda: f"({g('S')}).set({rng.choice('01')}, {g('T')})",
            ]
    elif type_ == "W":
        forms = [lambda: f"M.w({g('S')}, {g('T')})", lambda: f"W {{ n = 1, v = {g('S')}, t = {g('T')} }}", lambda: let("T", "W", env, d)]
    elif type_ == "L":
        forms = [
            lambda: f"M.cons({g('T')}, {g('L')})",
            lambda: f"&List.Cons {{ head = {g('T')}, tail = {g('L')} }}",
            lambda: f"M.lmap({g('L')}, {g('T')})",
            lambda: f"M.ltail({g('L')})",
            lambda: f"(if {g('B')} then {g('L')} else {g('L')})",
            lambda: match("L", env, d),
            lambda: let("L", "L", env, d),
        ]
    else:
        forms = [
            lambda: f"M.eqt({g('T')}, {g('T')})",
            lambda: f"({g('B')} and {g('B')})",
            lambda: f"({g('B')} or {g('B')})",
            lambda: f"(({g('S')}).len() > 2)",
            lambda: rng.choice(["true", "false"]),
        ]
    return rng.choice(forms)()


def let(bound, result, env, d):
    x = name("x")
    init = gen(bound, env, d)
    return f"(let {x} = {init} in {gen(result, env + [(x, bound)], d)})"


def match(result, env, d):
    h, t = name("h"), name("r")
    subject = gen("L", env, d)
    nil = gen(result, env, d)
    cons = gen(result, env + [(h, "T"), (t, "L")], d)
    return f"(match {subject} with | List.Nil -> {nil} | List.Cons {{ head = {h}, tail = {t} }} -> {cons})"


def closure(result, env, d):
    p = name("p")
    body = gen(result, env + [(p, "T")], d)
    return f"(|{p}: Text| {body})({gen('T', env, d)})"


def make(env, d):
    return f"Span<Text>.make(2, |i| {gen('T', env, d)})"


ENV = [("t1", "T"), ("t2", "T"), ("s1", "S"), ("s2", "S"), ("l1", "L"), ("w1", "W")]
PRE = (
    'let t1 = fmt("a{}", 1) in let t2 = fmt("b{}", 2) in let s1 = M.mk(3, 1) in let s2 = M.mk(2, 2) in '
    'let l1 = M.cons(fmt("c{}", 3), M.cons(fmt("d{}", 4), &List.Nil)) in let w1 = M.w(M.mk(2, 3), fmt("w{}", 5)) in '
)
print("=== fuzz *")
print(DECLS.replace("SETS", SETS if with_set else "").rstrip())
print("---")
for _ in range(count):
    fresh[0] = 0
    depth = rng.choice([2, 3, 3, 4])
    top = rng.choice(["T", "S", "L"])
    e = gen(top, ENV, depth)
    shown = {"T": e, "S": f'M.all({e}, 0, "")', "L": f'M.lcat({e}, "")'}[top]
    print(f"{PRE}show({shown})")
