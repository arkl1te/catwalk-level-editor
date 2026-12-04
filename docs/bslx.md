# .bslx

`.bslx` is Oni's BSL with a few additions. Put a `.bslx` next to your `.bsl` files in
`IGMD/<level>/` (in the Scripts panel: **New bslx file**). Build turns each one into a plain
`.bsl` of the same name, so the game needs nothing new. Everything plain BSL accepts works in
`.bslx` too.

The status bar's **BSL preview** shows that `.bsl` beside your file as you type.

## Additions

### switch

```
switch (save_point) {
case 0: start_training()
case 1, 2: skip_training()
default: dmsg("unknown save point")
}
```

Only the matching case runs: there is no falling through into the next one, and `break` is
optional. Case values are numbers, strings, consts or enum members.

### A safe return

```
func void open_door(int id)
{
	if (id == 0)
		return
	door_unlock id
}
```

In plain BSL, a `return` inside an `if` ends the function even when the `if` is false. In
`.bslx` it only ends it when it runs.

### enum and const

```
enum Stage { None, Movement, Jump, Fighting = 4 }
const MaxHits = 3
const float Speed = 1.5

var int stage = Stage.None
```

Write `Stage.Jump`, or just `Jump`. Build writes the number in its place.

### Functions with =>

```
func int twice(int v) => v + v
func bool inside(int volume) => trigvolume_count(volume) == 1
func void hello(void) => dmsg("hello")
```

A function that returns nothing does one statement after the `=>`.

### struct

```
struct Point { float x; float y; }

func Point add(Point a, Point b) => Point(a.x + b.x, a.y + b.y)

var Point spot
spot = add(Point(1.0, 2.0), Point(0.5, 0.5))
spot.x = 0.0
```

You can pass structs to functions, return them and copy them. Game commands take their fields
(`spot.x`), not whole structs.

### Ternary

```
var hits = too_many(n) ? MaxHits : n
```

Only the side that's picked runs.

### var without a type

```
var count = 0
var name = "griffin"
var spot = Point(0.0, 0.0)
```

The type comes from the value and stays fixed, as in C#.

### &&, ||, ==, !=

```
if (hits > 1 && !too_many(hits) || hits == 0)
	hello()
```

`&&` and `||` (and `and` / `or`) only evaluate the right side when it matters. Plain BSL always
evaluates both.

## What Build also fixes

Build also writes around these plain BSL problems:

- An `else` no longer runs when the `if` before it was taken and contained another `if`.
- A `var` inside a function no longer makes the assignments in skipped branches run.
- `5-6` and `x-1` no longer go wrong.
- Mixing ints and floats now works (`1 + 1.5` is 2.5).
- `true` and `false` now always compare right.
- A call can now be an argument (`dmsg(name_of(who))`).

## Checked as you type

These are reported in the Scripts panel and stop the Build:

- unknown names
- wrong argument types
- `sleep` in a function that returns a value
- calls nesting more than 6 deep (Oni stops the script at the 7th, commands included)
- names Oni reads as numbers, like `f1x`
- a level whose words would overflow the game's 32 KB word table

## Still not there

- No loops. Use `schedule f() repeat 5 every 30`, or a function that ends with `sleep 30`
  and then forks itself.
- No joining strings, and no `*` or `/`. BSL has neither.
- Functions are not values: no lambdas.
- Names starting with `bx_` are Build's own.
