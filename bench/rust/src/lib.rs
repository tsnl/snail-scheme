//! The benchmarks of ../*.snail as a Rust programmer would write them, and,
//! where that differs in kind, a twin with the same data structure.

#[no_mangle]
pub extern "C" fn fib(n: i32) -> i32 {
    if n < 2 {
        n
    } else {
        fib(n - 1) + fib(n - 2)
    }
}

#[no_mangle]
pub extern "C" fn collatz(limit: i64) -> i32 {
    let mut sum = 0i32;
    for start in 1..limit {
        let mut n = start;
        let mut count = 0i32;
        while n != 1 {
            n = if n % 2 == 0 { n / 2 } else { 3 * n + 1 };
            count += 1;
        }
        sum = sum.wrapping_add(count);
    }
    sum
}

struct P {
    x: f64,
    y: f64,
    vx: f64,
    vy: f64,
}

#[no_mangle]
pub extern "C" fn particle(n: i32) -> f64 {
    let mut p = P { x: 1.0, y: 0.0, vx: 0.0, vy: 1.0 };
    let dt = 0.001;
    for _ in 0..n {
        p.vx -= p.x * dt;
        p.vy -= p.y * dt;
        p.x += p.vx * dt;
        p.y += p.vy * dt;
    }
    p.x + p.y
}

/// Idiomatic: a Vec, mapped in place by `collect`.
#[no_mangle]
pub extern "C" fn list_vec(reps: i32, len: i32) -> i32 {
    let mut acc = 0i32;
    for _ in 0..reps {
        let xs: Vec<i32> = (1..=len).collect();
        let xs: Vec<i32> = xs.into_iter().map(|x| x + 1).collect();
        let xs: Vec<i32> = xs.into_iter().map(|x| x + 1).collect();
        acc = acc.wrapping_add(xs.iter().sum::<i32>());
    }
    acc
}

enum List {
    Nil,
    Cons(i32, Box<List>),
}

fn build(n: i32) -> Box<List> {
    let mut acc = Box::new(List::Nil);
    for head in (1..=n).rev() {
        acc = Box::new(List::Cons(head, acc));
    }
    acc
}

fn map(xs: Box<List>) -> Box<List> {
    match *xs {
        List::Nil => Box::new(List::Nil),
        List::Cons(head, tail) => Box::new(List::Cons(head + 1, map(tail))),
    }
}

fn sum(xs: Box<List>) -> i32 {
    let mut acc = 0i32;
    let mut rest = xs;
    loop {
        match *rest {
            List::Nil => return acc,
            List::Cons(head, tail) => {
                acc = acc.wrapping_add(head);
                rest = tail;
            }
        }
    }
}

/// The twin: the same boxed list, each function taking its list by value.
#[no_mangle]
pub extern "C" fn list_box(reps: i32, len: i32) -> i32 {
    let mut acc = 0i32;
    for _ in 0..reps {
        acc = acc.wrapping_add(sum(map(map(build(len)))));
    }
    acc
}

struct Node {
    left: Option<Box<Node>>,
    key: i32,
    right: Option<Box<Node>>,
}

fn insert(tree: &mut Option<Box<Node>>, key: i32) {
    match tree {
        None => *tree = Some(Box::new(Node { left: None, key, right: None })),
        Some(node) if key < node.key => insert(&mut node.left, key),
        Some(node) => insert(&mut node.right, key),
    }
}

fn total(tree: &Option<Box<Node>>) -> i32 {
    match tree {
        None => 0,
        Some(node) => total(&node.left)
            .wrapping_add(node.key)
            .wrapping_add(total(&node.right)),
    }
}

/// Idiomatic: the tree is changed where it is, through `&mut`.
#[no_mangle]
pub extern "C" fn tree_mut(n: i32) -> i32 {
    let mut root = None;
    let mut seed = 1u32;
    for _ in 0..n {
        seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
        insert(&mut root, (seed >> 8) as i32);
    }
    total(&root)
}

/// Build the tree once, then walk it many times through `&`.
#[no_mangle]
pub extern "C" fn tree_walk(n: i32, walks: i32) -> i32 {
    let mut root = None;
    let mut seed = 1u32;
    for _ in 0..n {
        seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
        insert(&mut root, (seed >> 8) as i32);
    }
    let mut acc = 0i32;
    for _ in 0..walks {
        // Without this the compiler walks the tree once and multiplies.
        acc = acc.wrapping_add(total(std::hint::black_box(&root)));
    }
    acc
}

enum Tree {
    Leaf,
    Node(Box<Tree>, i32, Box<Tree>),
}

fn inserted(tree: Box<Tree>, key: i32) -> Box<Tree> {
    match *tree {
        Tree::Leaf => Box::new(Tree::Node(Box::new(Tree::Leaf), key, Box::new(Tree::Leaf))),
        Tree::Node(left, at, right) if key < at => {
            Box::new(Tree::Node(inserted(left, key), at, right))
        }
        Tree::Node(left, at, right) => Box::new(Tree::Node(left, at, inserted(right, key))),
    }
}

fn total_of(tree: &Tree) -> i32 {
    match tree {
        Tree::Leaf => 0,
        Tree::Node(left, key, right) => total_of(left)
            .wrapping_add(*key)
            .wrapping_add(total_of(right)),
    }
}

/// The twin: each insert takes the tree and answers a new one.
#[no_mangle]
pub extern "C" fn tree_rebuilt(n: i32) -> i32 {
    let mut root = Box::new(Tree::Leaf);
    let mut seed = 1u32;
    for _ in 0..n {
        seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
        root = inserted(root, (seed >> 8) as i32);
    }
    total_of(&root)
}

#[no_mangle]
pub extern "C" fn histogram(n: i32) -> i32 {
    let mut counts = vec![0i32; 256];
    let mut seed = 1u32;
    for _ in 0..n {
        seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
        counts[((seed >> 8) % 256) as usize] += 1;
    }
    counts
        .iter()
        .fold(0i32, |acc, &count| acc.wrapping_mul(31).wrapping_add(count))
}
