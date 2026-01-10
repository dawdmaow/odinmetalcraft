package main

import "core:log"
import "core:slice"
import "core:testing"

Stack_Cell :: struct {
	x: int,
	k: int,
	w: int,
}

Interval :: struct($S: typeid, $T: typeid) {
	start: S,
	end:   S,
	max:   S,
	data:  T,
}

II_Tree :: struct($S: typeid, $T: typeid) {
	intervals: [dynamic]Interval(S, T),
	max_level: int,
}

// interval_make :: proc($S: typeid, $T: typeid, start: S, end: S, data: T) -> Interval(S, T) {
// 	return Interval(S, T){start = start, end = end, max = end, data = data}
// }

// ii_tree_make :: proc($S: typeid, $T: typeid, allocator := context.allocator) -> II_Tree(S, T) {
// 	return II_Tree(S, T){intervals = make([dynamic]Interval(S, T), allocator), max_level = -1}
// }

ii_tree_destroy :: proc(tree: ^II_Tree($S, $T)) {
	delete(tree.intervals)
}

ii_tree_add :: proc(tree: ^II_Tree($S, $T), s: S, e: S, d: T) {
	// append(&tree.intervals, interval_make(S, T, s, e, d))
	append(&tree.intervals, Interval(S, T){start = s, end = e, max = e, data = d})
}

index_core :: proc(a: ^[dynamic]Interval($S, $T)) -> int {
	if len(a) == 0 {
		return -1
	}

	last_i: int
	last: S

	for i := 0; i < len(a); i += 2 {
		last_i = i
		a[i].max = a[i].end
		last = a[i].max
	}

	k := 1
	for (1 << uint(k)) <= len(a) {
		x := 1 << uint(k - 1)
		i0 := (x << 1) - 1
		step := x << 2

		for i := i0; i < len(a); i += step {
			el := a[i - x].max
			er: S
			if i + x < len(a) {
				er = a[i + x].max
			} else {
				er = last
			}
			e := a[i].end
			e = max(e, el)
			e = max(e, er)
			a[i].max = e
		}

		if (last_i >> uint(k)) & 1 != 0 {
			last_i = last_i - x
		} else {
			last_i = last_i + x
		}

		if last_i < len(a) && a[last_i].max > last {
			last = a[last_i].max
		}

		k += 1
	}

	return k - 1
}

ii_tree_index :: proc(tree: ^II_Tree($S, $T)) {
	for i := 1; i < len(tree.intervals); i += 1 {
		key := tree.intervals[i]
		j := i - 1
		for j >= 0 && tree.intervals[j].start > key.start {
			tree.intervals[j + 1] = tree.intervals[j]
			j -= 1
		}
		tree.intervals[j + 1] = key
	}
	tree.max_level = index_core(&tree.intervals)
}

ii_tree_overlap :: proc(tree: ^II_Tree($S, $T), st: S, en: S, out: ^[dynamic]int) -> bool {
	clear(out)

	if tree.max_level < 0 {
		return false
	}

	stack: [64]Stack_Cell
	t := 0

	stack[t] = Stack_Cell {
		x = (1 << uint(tree.max_level)) - 1,
		k = tree.max_level,
		w = 0,
	}
	t += 1

	for t > 0 {
		t -= 1
		z := stack[t]

		if z.k <= 3 {
			i0 := (z.x >> uint(z.k)) << uint(z.k)
			i1 := i0 + (1 << uint(z.k + 1)) - 1
			if i1 >= len(tree.intervals) {
				i1 = len(tree.intervals)
			}

			for i := i0; i < i1 && tree.intervals[i].start < en; i += 1 {
				if st < tree.intervals[i].end {
					append(out, i)
				}
			}
		} else if z.w == 0 {
			y := z.x - (1 << uint(z.k - 1))
			stack[t] = Stack_Cell {
				x = z.x,
				k = z.k,
				w = 1,
			}
			t += 1

			if y >= len(tree.intervals) || tree.intervals[y].max > st {
				stack[t] = Stack_Cell {
					x = y,
					k = z.k - 1,
					w = 0,
				}
				t += 1
			}
		} else if z.x < len(tree.intervals) && tree.intervals[z.x].start < en {
			if st < tree.intervals[z.x].end {
				append(out, z.x)
			}
			stack[t] = Stack_Cell {
				x = z.x + (1 << uint(z.k - 1)),
				k = z.k - 1,
				w = 0,
			}
			t += 1
		}
	}

	return len(out) > 0
}

ii_tree_size :: proc(tree: ^II_Tree($S, $T)) -> int {
	return len(tree.intervals)
}

ii_tree_start :: proc(tree: ^II_Tree($S, $T), i: int) -> S {
	return tree.intervals[i].start
}

ii_tree_end :: proc(tree: ^II_Tree($S, $T), i: int) -> S {
	return tree.intervals[i].end
}

ii_tree_data :: proc(tree: ^II_Tree($S, $T), i: int) -> T {
	return tree.intervals[i].data
}

@(test)
interval_tree_test :: proc(t: ^testing.T) {
	// tree := ii_tree_make(int, string)
	tree: II_Tree(int, string)
	// defer delete(tree.intervals)

	ii_tree_add(&tree, 1, 10, "A")
	ii_tree_add(&tree, 2, 20, "B")
	ii_tree_add(&tree, -10, 0, "C")
	ii_tree_add(&tree, 0, 10, "D")
	ii_tree_add(&tree, 5, 100, "E")

	ii_tree_index(&tree)

	testing.expect(t, ii_tree_size(&tree) == 5, "tree should have 5 intervals")

	results := make([dynamic]int)
	defer delete(results)

	found := ii_tree_overlap(&tree, 5, 7, &results)
	testing.expect(t, found, "should find overlaps for [5, 7)")
	testing.expect_value(t, len(results), 4)

	found = ii_tree_overlap(&tree, -5, 1, &results)
	testing.expect(t, found, "should find overlaps for [-5, 1)")
	testing.expect(t, len(results) == 2, "should find 2 overlaps (C, D)")

	found = ii_tree_overlap(&tree, 50, 60, &results)
	testing.expect(t, found, "should find overlaps for [50, 60)")
	testing.expect(t, len(results) == 1, "should find 1 overlap (E)")
	if len(results) > 0 {
		testing.expect(t, ii_tree_data(&tree, results[0]) == "E", "overlap should be E")
	}

	found = ii_tree_overlap(&tree, 200, 300, &results)
	testing.expect(t, !found, "should find no overlaps for [200, 300)")
	testing.expect(t, len(results) == 0, "results should be empty")

}
