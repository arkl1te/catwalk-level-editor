## .bslx: Catwalk's BSL with switch, safe return, enum and const, functions written
## with =>, struct, the ternary ?:, var without a type, and && / || (also ==, !=).
## Build turns each .bslx of a level into plain .bsl that runs in any Oni (Oni.exe
## untouched, no Arklite needed), written only in the forms that ran right in the
## game. What it works around, all seen in hidden runs of retail Oni.exe:
##
## - A `var` inside a function makes every assignment of a skipped branch run until
##   the script sleeps: no var in the output's functions. Locals and the compiler's
##   own values are extra parameters at the end (missing arguments are 0), or, past
##   the 8 parameters a function may have, globals of that function.
## - else runs as well when the taken then-branch holds an if, and nested { } past 6
##   crash the game: no else, no nested braces. Every if keeps whether it runs in a
##   flag (an int, 0 or 1), and each statement of its body is `if (flag) statement`.
## - return ends the function even inside an if that is false: the only return is the
##   function's last line; an earlier return clears the flags of the blocks around it.
## - The expression evaluator pops one operator, takes at most 4, and a call inside an
##   argument list replaces the outer call: one operation per line, every argument a
##   plain value (three-address code). Mixed int/float maths has no conversion: the
##   int goes through a float first. bool variables carry 3 garbage bytes: bools are
##   ints, and the game's bool variables are read through one.
## - `x-1` doesn't lex and `f1x` names break the file: the output spaces its
##   operators and never makes such names.
## - and/or evaluate both sides: &&, ||, and, or and ?: only run the side they need.
##
## Calls nest at most 6 deep per script (commands included), a file takes at most
## 8192 tokens and a level's distinct words 32 KB: the compiler checks the first,
## splits big files and counts the words.

import std/[os, strutils, tables, sets]
import bsldefs, bslparse

const
  BslxKeywords* = {
    "switch": "switch (value) { case 1: ... case 2, 3: ... default: ... } runs the case whose value " &
      "matches (only that one: no falling into the next), default when none does. Values are " &
      "numbers, strings, consts or enum members.",
    "case": "case value: (or case a, b:) starts the statements switch runs for that value, up to the " &
      "next case.",
    "default": "default: the statements switch runs when no case matches.",
    "break": "Leaves the switch case early.",
    "enum": "enum Name { A, B, C = 10 }: names for whole numbers (A is 0, B 1, C 10). Write Name.A, " &
      "or just A.",
    "const": "const name = value; a value with a name: Build writes the value wherever it's used.",
    "struct": "struct Name { float x; float y; } bundles values: var Name p = Name(1.0, 2.0); p.x = 3.0; " &
      "Pass it to functions and return it like any value.",
    "var": "var type name = value; or var name = value (the type is the value's). Outside functions " &
      "it is global to all of the level's script files; inside one it lasts for that call.",
    "return": "Leaves the function, giving back a value if it returns one: return x. In .bslx it only " &
      "leaves when it runs (plain BSL leaves even inside an if that is false).",
    "else": "else after an if runs when its condition was false. else if chains work.",
    "and": "a and b (or a && b): true when both are true; b only runs when a is true.",
    "or": "a or b (or a || b): true when either is true; b only runs when a is false."}.toTable

  BslxWords* = ["switch", "case", "default", "break", "enum", "const", "struct"]
  Prefix = "bx_"           ## Names the compiler makes start with this.
  MaxParams = 8
  MaxDepth = 6
  MaxFileTokens = 8000     ## The game's limit is 8192 per file (0x47d9d7).
  LexemeLimit = 32760      ## The shared word table (0x478081): 32800 crashed the game at load.

# --- lexer -------------------------------------------------------------------------------

const
  IdStart = {'a'..'z', 'A'..'Z', '_'}
  IdChar = IdStart + {'0'..'9'}

proc lexBslx*(lines: seq[string]): seq[Tok] =
  ## BSL's tokens, with - always an operator and the two-character operators
  ## == != <= >= && || => as one token. f60 is still the number 60.
  for ln, s in lines:
    var i = 0
    while i < s.len:
      let c = s[i]
      if c in Whitespace:
        inc i
        continue
      let start = i
      var kind: TokKind
      if c == '#':
        i = s.len
        kind = tkComment
      elif c == '"':
        inc i
        while i < s.len and s[i] != '"': inc i
        if i < s.len: inc i
        kind = tkString
      elif c in Digits or (c == '.' and i + 1 < s.len and s[i + 1] in Digits):
        inc i
        while i < s.len and s[i] in Digits + {'.'}: inc i
        kind = tkNumber
      elif c in IdStart:
        var j = i + 1
        while j < s.len and s[j] in Digits + {'.'}: inc j
        if c == 'f' and j > i + 1 and (j >= s.len or s[j] notin IdChar):
          i = j
          kind = tkNumber
        else:
          while i < s.len and s[i] in IdChar: inc i
          kind = tkIdent
      else:
        inc i
        if i < s.len and (s[start .. i] in ["==", "!=", "<=", ">=", "&&", "||", "=>"]): inc i
        kind = tkPunct
      result.add Tok(kind: kind, line: ln, col: start, len: i - start, text: s[start ..< i])

# --- the program -------------------------------------------------------------------------

type
  TyK = enum tyVoid, tyInt, tyFloat, tyBool, tyString, tyStruct, tyWord, tyAny
  Ty = object
    k: TyK
    s: string                   ## tyStruct: its name.

  EK = enum eInt, eFloat, eStr, eBool, eName, eField, eCall, eUn, eBin, eTern
  Ex = ref object
    k: EK
    t, a, z: int                ## Its main token; its first and last.
    iv: int
    fv: float
    sv: string                  ## Literal text, name, field, callee or operator.
    kids: seq[Ex]
    ci: int                     ## eCall: index in the unit's Analysis.calls.

  SK = enum sExpr, sAssign, sVar, sConst, sIf, sSwitch, sReturn, sBreak, sSleep, sFork, sSchedule, sBlock
  CaseB = object
    t: int
    vals: seq[Ex]
    isDefault: bool
    body: seq[St]
  St = ref object
    k: SK
    t: int
    lhs, e, e2, e3: Ex
    name, tyName: string
    nameT, tyT: int
    body, els: seq[St]
    hasElse: bool
    cases: seq[CaseB]
    repeat: bool

  Par = object
    tyName, name: string
    tyT, t: int
    ty: Ty

  Fn = ref object
    name: string
    t, unit, decl: int
    retName: string
    retT: int
    ret: Ty
    params: seq[Par]
    body: seq[St]
    calledFromBsl: bool         ## Plain .bsl calls it directly: it gets the probe wrapper.
    callees: HashSet[string]    ## Called directly (not fork/schedule), commands included.
    sleeps: bool
    lowered: bool
    outText: string
    globalsText: string

  StructD = ref object
    name: string
    t, unit: int
    fields: seq[Par]
  EnumD = ref object
    name: string
    t, unit: int
    members: seq[(string, int, int)]
  CV = object
    ty: Ty
    i: int
    f: float
    s: string
  ConstD = ref object
    name: string
    t, unit: int
    st: St
    done, busy: bool
    v: CV
  GlobalD = ref object
    name: string
    t, unit: int
    st: St
    ty: Ty
    typed: bool

  TopK = enum topFunc, topGlobal, topConst, topStruct, topEnum
  Unit = object
    path: string
    lines: seq[string]
    an: Analysis
    sig: seq[int]
    order: seq[(TopK, string)]

  Prog = ref object
    units: seq[Unit]
    defs: BslDefs
    idx: ProjectIndex
    funcs: Table[string, Fn]
    structs: Table[string, StructD]
    enums: Table[string, EnumD]
    members: Table[string, seq[(EnumD, int)]]
    consts: Table[string, ConstD]
    globals: Table[string, GlobalD]
    usedNames: HashSet[string]  ## Every name the output can't take for a local.
    probeUsed: bool

proc ty(k: TyK): Ty = Ty(k: k)
proc `$`(t: Ty): string =
  case t.k
  of tyVoid: "void"
  of tyInt: "int"
  of tyFloat: "float"
  of tyBool: "bool"
  of tyString, tyWord: "string"
  of tyStruct: t.s
  of tyAny: "a value"
proc isNum(t: Ty): bool = t.k in {tyInt, tyFloat, tyBool, tyAny}
proc isStr(t: Ty): bool = t.k in {tyString, tyWord}

proc an(pr: Prog, u: int): Analysis = pr.units[u].an

proc err(pr: Prog, u, t: int, msg: string, error = true) =
  let a = pr.an(u)
  if t < 0 or t >= a.toks.len:
    a.diags.add Diag(line: 0, col: 0, len: 1, msg: msg, error: error)
  else:
    let k = a.toks[t]
    a.diags.add Diag(line: k.line, col: k.col, len: max(1, k.len), msg: msg, error: error)

proc errSpan(pr: Prog, u: int, e: Ex, msg: string, error = true) =
  let a = pr.an(u)
  if e == nil or e.a < 0:
    pr.err(u, -1, msg, error)
    return
  let x = a.toks[e.a]
  let y = a.toks[e.z]
  let len = if x.line == y.line: y.col + y.len - x.col else: x.len
  a.diags.add Diag(line: x.line, col: x.col, len: max(1, len), msg: msg, error: error)

proc setSem(pr: Prog, u, t: int, s: Sem) =
  if t >= 0 and t < pr.an(u).toks.len: pr.an(u).toks[t].sem = s

# --- parser ------------------------------------------------------------------------------

type Ps = object
  pr: Prog
  u: int
  p: int
  fnDecl: int

proc sig(ps: Ps): lent seq[int] = ps.pr.units[ps.u].sig
proc ti(ps: Ps, k = 0): int =
  let i = ps.p + k
  if i >= 0 and i < ps.sig.len: ps.sig[i] else: -1
proc tk(ps: Ps, k = 0): Tok =
  let i = ps.ti(k)
  if i >= 0: ps.pr.an(ps.u).toks[i] else: Tok(kind: tkPunct, line: int.high, text: "")
proc atEnd(ps: Ps): bool = ps.p >= ps.sig.len
proc isP(t: Tok, s: string): bool = t.kind == tkPunct and t.text == s
proc isW(t: Tok, s: string): bool = t.kind == tkIdent and t.text == s
proc err(ps: Ps, msg: string, k = 0) = ps.pr.err(ps.u, ps.ti(k), msg)
proc sem(ps: Ps, s: Sem, k = 0) = ps.pr.setSem(ps.u, ps.ti(k), s)
proc lastTi(ps: Ps): int = ps.ti(-1)

proc lineEnds(ps: Ps, line: int): bool =
  ## The token at p doesn't continue a statement on line.
  let t = ps.tk
  ps.atEnd or t.line != line or t.isP(";") or t.isP("}") or t.isP("{")

proc expect(ps: var Ps, s: string, what: string): bool =
  if ps.tk.isP(s):
    ps.sem(semPunct)
    inc ps.p
    return true
  ps.err(what)

proc skipSemi(ps: var Ps) =
  while ps.tk.isP(";"):
    ps.sem(semPunct)
    inc ps.p

const BinOps = ["?", "||", "&&", "==", "!=", "<", ">", "<=", ">=", "+", "-"]

proc binPrec(t: Tok): (int, string) =
  if t.kind == tkPunct:
    case t.text
    of "?": (1, "?")
    of "||": (2, "||")
    of "&&": (3, "&&")
    of "==", "!=": (4, t.text)
    of "<", ">", "<=", ">=": (5, t.text)
    of "+", "-": (6, t.text)
    else: (0, "")
  elif t.kind == tkIdent:
    case t.text
    of "or": (2, "||")
    of "and": (3, "&&")
    of "eq": (4, "==")
    of "ne": (4, "!=")
    else: (0, "")
  else: (0, "")

proc newCall(ps: var Ps, name: string, nameT: int, paren: bool): int =
  let a = ps.pr.an(ps.u)
  result = a.calls.len
  a.calls.add Call(name: name, tok: nameT, paren: paren, open: -1, close: -1)
  a.toks[nameT].call = result

proc finishCall(ps: var Ps, ci: int, args: seq[Ex]) =
  let a = ps.pr.an(ps.u)
  for k, x in args:
    a.calls[ci].args.add x.a .. x.z
    for j in x.a .. x.z:
      if a.toks[j].call < 0 and a.toks[j].kind != tkComment:
        a.toks[j].call = ci
        a.toks[j].arg = k
  a.calls[ci].last = max(a.calls[ci].tok, ps.lastTi)

proc expr(ps: var Ps, minPrec = 1): Ex

proc primary(ps: var Ps): Ex =
  let t = ps.tk
  let i = ps.ti
  if ps.atEnd:
    ps.err("A value should follow", -1)
    return Ex(k: eInt, t: ps.lastTi, a: ps.lastTi, z: ps.lastTi)
  case t.kind
  of tkNumber:
    ps.sem(semNumber)
    inc ps.p
    let v = numberValue(t.text)
    if '.' in v:
      try: return Ex(k: eFloat, t: i, a: i, z: i, fv: parseFloat(v), sv: v)
      except ValueError: discard
      ps.pr.err(ps.u, i, "Not a number: " & t.text)
      return Ex(k: eFloat, t: i, a: i, z: i)
    try: return Ex(k: eInt, t: i, a: i, z: i, iv: parseInt(v), sv: v)
    except ValueError:
      ps.pr.err(ps.u, i, "Not a whole number the game can hold: " & t.text)
      return Ex(k: eInt, t: i, a: i, z: i)
  of tkString:
    ps.sem(semString)
    inc ps.p
    if t.len < 2 or t.text[^1] != '"': ps.pr.err(ps.u, i, "Missing \" at the end of the string")
    let s = if t.len >= 2 and t.text[^1] == '"': t.text[1 ..< ^1] else: t.text[1 .. ^1]
    return Ex(k: eStr, t: i, a: i, z: i, sv: s)
  of tkIdent:
    if t.text in ["true", "false"]:
      ps.sem(semKeyword)
      inc ps.p
      return Ex(k: eBool, t: i, a: i, z: i, iv: ord(t.text == "true"))
    if t.text in Keywords or t.text in BslxWords:
      ps.sem(semKeyword)
      ps.err(t.text & " can't be used as a value")
      inc ps.p
      return Ex(k: eInt, t: i, a: i, z: i)
    inc ps.p
    return Ex(k: eName, t: i, a: i, z: i, sv: t.text)
  of tkPunct:
    if t.isP("("):
      ps.sem(semPunct)
      inc ps.p
      let e = ps.expr()
      if ps.tk.isP(")"):
        ps.sem(semPunct)
        inc ps.p
      else: ps.pr.err(ps.u, i, "Missing )")
      e.a = i
      e.z = ps.lastTi
      return e
    ps.err("Unexpected " & t.text & ": a value should be here")
    inc ps.p
    return Ex(k: eInt, t: i, a: i, z: i)
  of tkComment: discard

proc postfix(ps: var Ps, e: Ex): Ex =
  result = e
  while not ps.atEnd:
    let t = ps.tk
    if t.isP(".") and ps.tk(1).kind == tkIdent:
      ps.sem(semPunct)
      let f = ps.ti(1)
      ps.p += 2
      result = Ex(k: eField, t: f, a: result.a, z: f, sv: ps.pr.an(ps.u).toks[f].text, kids: @[result])
    elif t.isP("(") and result.k == eName and t.line == ps.pr.an(ps.u).toks[result.z].line:
      let ci = ps.newCall(result.sv, result.t, true)
      ps.pr.an(ps.u).calls[ci].open = ps.ti
      ps.sem(semPunct)
      inc ps.p
      var args: seq[Ex]
      if ps.tk.isP(")"):
        ps.pr.an(ps.u).calls[ci].close = ps.ti
        ps.sem(semPunct)
        inc ps.p
      else:
        while not ps.atEnd:
          args.add ps.expr()
          if ps.tk.isP(","):
            ps.sem(semPunct)
            inc ps.p
            continue
          if ps.tk.isP(")"):
            ps.pr.an(ps.u).calls[ci].close = ps.ti
            ps.sem(semPunct)
            inc ps.p
          else: ps.pr.err(ps.u, ps.pr.an(ps.u).calls[ci].open, "Missing )")
          break
      ps.finishCall(ci, args)
      result = Ex(k: eCall, t: result.t, a: result.a, z: ps.lastTi, sv: result.sv, kids: args, ci: ci)
    else: break

proc unary(ps: var Ps): Ex =
  let t = ps.tk
  if t.isP("!") or t.isP("-"):
    let i = ps.ti
    ps.sem(semOperator)
    inc ps.p
    let k = ps.unary()
    return Ex(k: eUn, t: i, a: i, z: k.z, sv: t.text, kids: @[k])
  ps.postfix(ps.primary())

proc expr(ps: var Ps, minPrec = 1): Ex =
  result = ps.unary()
  while not ps.atEnd:
    let (pr, op) = binPrec(ps.tk)
    if pr == 0 or pr < minPrec: break
    let i = ps.ti
    ps.sem(if ps.tk.kind == tkIdent: semOperator else: semPunct)
    inc ps.p
    if op == "?":
      let a = ps.expr(1)
      if ps.tk.isP(":"):
        ps.sem(semOperator)
        inc ps.p
      else: ps.err("Missing : of the ?: (condition ? this : that)")
      let b = ps.expr(1)
      result = Ex(k: eTern, t: i, a: result.a, z: b.z, kids: @[result, a, b])
    else:
      let r = ps.expr(pr + 1)
      result = Ex(k: eBin, t: i, a: result.a, z: r.z, sv: op, kids: @[result, r])

proc stmt(ps: var Ps): St
proc body(ps: var Ps): seq[St]

proc isTypeName(ps: Ps, k: int): bool =
  ## The word at p + k names a type (a type word, or any word followed by a name).
  let t = ps.tk(k)
  t.kind == tkIdent and (t.text in TypeWords or (ps.tk(k + 1).kind == tkIdent and
    ps.tk(k + 1).line == t.line and t.text notin Keywords and t.text notin BslxWords))

proc markType(ps: Ps, k = 0) =
  ps.sem(semType, k)

proc varStmt(ps: var Ps, isConst: bool): St =
  ## var [type] name [= value]; const [type] name = value
  let t = ps.tk
  result = St(k: (if isConst: sConst else: sVar), t: ps.ti, nameT: -1, tyT: -1)
  ps.sem(semKeyword)
  inc ps.p
  if ps.isTypeName(0) and ps.tk(1).kind == tkIdent:
    result.tyName = ps.tk.text
    result.tyT = ps.ti
    ps.markType()
    inc ps.p
  if ps.atEnd or ps.tk.kind != tkIdent or ps.tk.line != t.line:
    ps.err("A name should follow", -1)
    return
  result.name = ps.tk.text
  result.nameT = ps.ti
  ps.sem(semDeclName)
  ps.pr.an(ps.u).toks[ps.ti].defines = true
  inc ps.p
  if ps.tk.isP("="):
    ps.sem(semPunct)
    inc ps.p
    result.e = ps.expr()
  elif isConst: ps.pr.err(ps.u, result.nameT, "A const needs its value: const " & result.name & " = 5")
  elif result.tyName.len == 0:
    ps.pr.err(ps.u, result.nameT, "Give it a type or a value: var int " & result.name & ", or var " &
              result.name & " = 0")
  ps.skipSemi()

proc callArgsBare(ps: var Ps, nameT: int): Ex =
  ## name arg arg ... (the old way: the words to the end of the line).
  let line = ps.tk.line
  let name = ps.tk.text
  ps.p += 1
  let ci = ps.newCall(name, nameT, false)
  var args: seq[Ex]
  while not ps.lineEnds(line):
    let t = ps.tk
    if t.isP("-") and ps.tk(1).kind == tkNumber and ps.tk(1).line == line:
      let i = ps.ti
      ps.sem(semOperator)
      inc ps.p
      let n = ps.primary()
      args.add Ex(k: eUn, t: i, a: i, z: n.z, sv: "-", kids: @[n])
    elif t.kind in {tkNumber, tkString, tkIdent}:
      args.add ps.primary()
      if args[^1].k == eName and ps.tk.isP(".") and ps.tk(1).kind == tkIdent and ps.tk.line == line:
        args[^1] = ps.postfix(args[^1])
    else:
      ps.err("Unexpected " & t.text & " among the arguments: write the call with ( ) to pass an expression")
      inc ps.p
  ps.finishCall(ci, args)
  Ex(k: eCall, t: nameT, a: nameT, z: ps.lastTi, sv: name, kids: args, ci: ci)

proc callStmt(ps: var Ps, what: string): Ex =
  ## The call fork / schedule take.
  let line = ps.tk.line
  if ps.atEnd or ps.tk.kind != tkIdent or ps.tk.line != line:
    ps.err(what & " needs a function to call", -1)
    return nil
  if ps.tk(1).isP("(") and ps.tk(1).line == line:
    let e = ps.postfix(ps.primary())
    if e.k != eCall: ps.err(what & " needs a function to call", -1)
    return (if e.k == eCall: e else: nil)
  ps.callArgsBare(ps.ti)

proc stmt(ps: var Ps): St =
  let t = ps.tk
  let i = ps.ti
  if t.isP(";"):
    ps.skipSemi()
    return nil
  if t.isP("{"):
    ps.sem(semPunct)
    inc ps.p
    result = St(k: sBlock, t: i, body: ps.body())
    if ps.tk.isP("}"):
      ps.sem(semPunct)
      inc ps.p
    else: ps.pr.err(ps.u, i, "Missing } for this {")
    return
  if t.kind != tkIdent:
    ps.err("Unexpected " & t.text & " (a statement starts with a name or keyword)")
    inc ps.p
    return nil
  case t.text
  of "var": return ps.varStmt(false)
  of "const": return ps.varStmt(true)
  of "if":
    ps.sem(semKeyword)
    inc ps.p
    result = St(k: sIf, t: i, e: ps.expr())
    let s = ps.stmt()
    if s != nil: result.body.add s
    if ps.tk.isW("else"):
      ps.sem(semKeyword)
      inc ps.p
      result.hasElse = true
      let s2 = ps.stmt()
      if s2 != nil: result.els.add s2
    return
  of "else":
    ps.sem(semKeyword)
    ps.err("else without an if before it")
    inc ps.p
    return nil
  of "switch":
    ps.sem(semKeyword)
    inc ps.p
    result = St(k: sSwitch, t: i, e: ps.expr())
    if not ps.expect("{", "switch needs its cases in { }: switch (x) { case 1: ... }"): return
    var open = false
    while not ps.atEnd and not ps.tk.isP("}"):
      let c = ps.tk
      if c.isW("case") or c.isW("default"):
        ps.sem(semKeyword)
        var cb = CaseB(t: ps.ti, isDefault: c.text == "default")
        inc ps.p
        if not cb.isDefault:
          while true:
            cb.vals.add ps.expr()
            if not ps.tk.isP(","): break
            ps.sem(semPunct)
            inc ps.p
        if ps.tk.isP(":"):
          ps.sem(semPunct)
          inc ps.p
        else: ps.err("Missing : after the case", -1)
        result.cases.add cb
        open = true
        continue
      let s = ps.stmt()
      if s == nil: continue
      if not open:
        ps.pr.err(ps.u, s.t, "A statement before the first case never runs: start with case value:")
        continue
      result.cases[^1].body.add s
    if not ps.expect("}", "Missing } at the end of the switch"): discard
    return
  of "return":
    ps.sem(semKeyword)
    inc ps.p
    result = St(k: sReturn, t: i)
    if not ps.lineEnds(t.line): result.e = ps.expr()
    ps.skipSemi()
    return
  of "break":
    ps.sem(semKeyword)
    inc ps.p
    ps.skipSemi()
    return St(k: sBreak, t: i)
  of "sleep":
    ps.sem(semKeyword)
    inc ps.p
    if ps.lineEnds(t.line):
      ps.err("sleep needs the ticks to wait: sleep 60", -1)
      return nil
    result = St(k: sSleep, t: i, e: ps.expr())
    ps.skipSemi()
    return
  of "fork":
    ps.sem(semKeyword)
    inc ps.p
    let c = ps.callStmt("fork")
    ps.skipSemi()
    if c == nil: return nil
    return St(k: sFork, t: i, e: c)
  of "schedule":
    ps.sem(semKeyword)
    inc ps.p
    let c = ps.callStmt("schedule")
    if c == nil: return nil
    if not ps.pr.an(ps.u).calls[c.ci].paren:
      ps.pr.err(ps.u, c.t, "Write the call with ( ): schedule " & c.sv & "() at 60")
    result = St(k: sSchedule, t: i, e: c)
    if ps.tk.isW("at"):
      ps.sem(semKeyword)
      inc ps.p
      result.e2 = ps.expr()
    elif ps.tk.isW("repeat"):
      ps.sem(semKeyword)
      inc ps.p
      result.repeat = true
      result.e2 = ps.expr()
      if ps.tk.isW("every"):
        ps.sem(semKeyword)
        inc ps.p
        result.e3 = ps.expr()
      else: ps.err("repeat needs every: schedule f() repeat 3 every 30", -1)
    else: ps.err("Say when: schedule f() at 60, or schedule f() repeat 3 every 30", -1)
    ps.skipSemi()
    return
  of "func", "struct", "enum":
    ps.sem(semKeyword)
    ps.err(t.text & " goes outside functions")
    inc ps.p
    return nil
  of "case", "default":
    ps.sem(semKeyword)
    ps.err(t.text & " belongs in a switch")
    inc ps.p
    return nil
  else: discard
  if t.text in Keywords and t.text notin ["true", "false"]:
    ps.sem(semKeyword)
    ps.err(t.text & " can't start a statement")
    inc ps.p
    return nil
  let n1 = ps.tk(1)
  if (n1.isP("=") or n1.isP(".")) and n1.line == t.line:
    let lhs = ps.postfix(ps.primary())
    if not ps.tk.isP("="):
      ps.err("Expected = (or a call)")
      return nil
    ps.sem(semPunct)
    inc ps.p
    result = St(k: sAssign, t: i, lhs: lhs, e: ps.expr())
  elif n1.isP("(") and n1.line == t.line:
    result = St(k: sExpr, t: i, e: ps.postfix(ps.primary()))
  else:
    result = St(k: sExpr, t: i, e: ps.callArgsBare(i))
  ps.skipSemi()

proc body(ps: var Ps): seq[St] =
  while not ps.atEnd and not ps.tk.isP("}"):
    let s = ps.stmt()
    if s != nil: result.add s

proc params(ps: var Ps, f: Fn) =
  if not ps.tk.isP("("): return
  ps.sem(semPunct)
  inc ps.p
  if ps.tk.isW("void") and ps.tk(1).isP(")"):
    ps.markType()
    inc ps.p
  while not ps.atEnd and not ps.tk.isP(")") and not ps.tk.isP("{"):
    if ps.tk.isP(","):
      ps.sem(semPunct)
      inc ps.p
      continue
    var p = Par(tyT: -1, t: -1)
    if ps.tk.kind == tkIdent and ps.tk(1).kind == tkIdent:
      p.tyName = ps.tk.text
      p.tyT = ps.ti
      ps.markType()
      inc ps.p
    if ps.tk.kind != tkIdent:
      ps.err("Unexpected " & ps.tk.text & " in the arguments")
      inc ps.p
      continue
    p.name = ps.tk.text
    p.t = ps.ti
    ps.sem(semLocal)
    ps.pr.an(ps.u).toks[ps.ti].defines = true
    if p.tyName.len == 0: ps.err("Give the argument a type: int " & p.name)
    inc ps.p
    f.params.add p
  discard ps.expect(")", "Missing ) after the arguments")

proc funcDecl(ps: var Ps) =
  let u = ps.u
  let first = ps.ti
  ps.sem(semKeyword)
  inc ps.p
  let f = Fn(unit: u, retT: -1)
  if ps.tk.kind == tkIdent and ps.tk(1).kind == tkIdent:
    f.retName = ps.tk.text
    f.retT = ps.ti
    ps.markType()
    inc ps.p
  if ps.tk.kind != tkIdent:
    ps.err("A function name should follow func")
    return
  f.name = ps.tk.text
  f.t = ps.ti
  ps.sem(semDeclName)
  let a = ps.pr.an(u)
  a.toks[f.t].defines = true
  inc ps.p
  ps.params(f)
  f.decl = a.decls.len
  var d = Decl(name: f.name, isFunc: true, typ: (if f.retName == "void": "" else: f.retName),
               line: a.toks[f.t].line, col: a.toks[f.t].col)
  for p in f.params: d.params.add (p.tyName, p.name)
  if f.params.len == 0: d.params.add ("void", "")
  a.decls.add d
  a.toks[f.t].decl = f.decl
  if ps.tk.isP("=>"):
    ps.sem(semOperator)
    let at = ps.ti
    inc ps.p
    if f.retName in ["", "void"]:
      # Returns nothing: => does one statement (a call, an assignment, sleep...).
      let s = ps.stmt()
      if s != nil: f.body.add s
    else:
      f.body.add St(k: sReturn, t: at, e: ps.expr())
    ps.skipSemi()
  elif ps.tk.isP("{"):
    ps.sem(semPunct)
    let open = ps.ti
    inc ps.p
    f.body = ps.body()
    if ps.tk.isP("}"):
      ps.sem(semPunct)
      inc ps.p
    else: ps.pr.err(u, open, "Missing } at the end of " & f.name)
  else:
    ps.err("The function's body should follow: { ... } or => value")
  for j in first .. max(first, ps.lastTi): a.toks[j].fn = f.decl
  if f.name in ps.pr.funcs:
    ps.pr.err(u, f.t, "There's already a function " & f.name & " (BSL names are global: the game " &
              "drops the rest of the file)")
  else: ps.pr.funcs[f.name] = f
  ps.pr.units[u].order.add (topFunc, f.name)

proc structDecl(ps: var Ps) =
  let u = ps.u
  ps.sem(semKeyword)
  inc ps.p
  if ps.tk.kind != tkIdent:
    ps.err("A struct name should follow")
    return
  let s = StructD(name: ps.tk.text, t: ps.ti, unit: u)
  ps.sem(semDeclName)
  ps.pr.an(u).toks[ps.ti].defines = true
  inc ps.p
  if not ps.expect("{", "The fields should follow in { }: struct " & s.name & " { float x; float y; }"): return
  while not ps.atEnd and not ps.tk.isP("}"):
    if ps.tk.isP(";") or ps.tk.isP(","):
      ps.sem(semPunct)
      inc ps.p
      continue
    if ps.tk.kind == tkIdent and ps.tk(1).kind == tkIdent:
      var p = Par(tyName: ps.tk.text, tyT: ps.ti, name: ps.tk(1).text, t: ps.ti(1))
      ps.markType()
      ps.sem(semDeclName, 1)
      ps.pr.an(u).toks[ps.ti(1)].defines = true
      ps.p += 2
      for q in s.fields:
        if q.name == p.name: ps.pr.err(u, p.t, s.name & " already has a field " & p.name)
      s.fields.add p
      continue
    ps.err("A field is a type and a name: float x")
    inc ps.p
  discard ps.expect("}", "Missing } at the end of the struct")
  ps.skipSemi()
  let a = ps.pr.an(u)
  a.decls.add Decl(name: s.name, typ: "struct", line: a.toks[s.t].line, col: a.toks[s.t].col)
  a.toks[s.t].decl = a.decls.high
  if s.fields.len == 0: ps.pr.err(u, s.t, "A struct needs fields")
  if s.name in ps.pr.structs: ps.pr.err(u, s.t, "There's already a struct " & s.name)
  else: ps.pr.structs[s.name] = s
  ps.pr.units[u].order.add (topStruct, s.name)

proc enumDecl(ps: var Ps) =
  let u = ps.u
  ps.sem(semKeyword)
  inc ps.p
  if ps.tk.kind != tkIdent:
    ps.err("An enum name should follow")
    return
  let e = EnumD(name: ps.tk.text, t: ps.ti, unit: u)
  ps.sem(semDeclName)
  ps.pr.an(u).toks[ps.ti].defines = true
  inc ps.p
  if not ps.expect("{", "The names should follow in { }: enum " & e.name & " { A, B, C }"): return
  var next = 0
  while not ps.atEnd and not ps.tk.isP("}"):
    if ps.tk.isP(",") or ps.tk.isP(";"):
      ps.sem(semPunct)
      inc ps.p
      continue
    if ps.tk.kind != tkIdent:
      ps.err("Expected a name")
      inc ps.p
      continue
    let nt = ps.ti
    let name = ps.tk.text
    ps.sem(semDeclName)
    ps.pr.an(u).toks[nt].defines = true
    inc ps.p
    if ps.tk.isP("="):
      ps.sem(semPunct)
      inc ps.p
      var neg = false
      if ps.tk.isP("-"):
        ps.sem(semOperator)
        neg = true
        inc ps.p
      if ps.tk.kind == tkNumber and '.' notin ps.tk.text:
        ps.sem(semNumber)
        try: next = parseInt(numberValue(ps.tk.text)) * (if neg: -1 else: 1)
        except ValueError: ps.err("Not a whole number")
        inc ps.p
      else:
        ps.err("An enum value is a whole number")
        inc ps.p
    for m in e.members:
      if m[0] == name: ps.pr.err(u, nt, e.name & " already has " & name)
    e.members.add (name, next, nt)
    inc next
  discard ps.expect("}", "Missing } at the end of the enum")
  ps.skipSemi()
  let a = ps.pr.an(u)
  a.decls.add Decl(name: e.name, typ: "enum", line: a.toks[e.t].line, col: a.toks[e.t].col)
  a.toks[e.t].decl = a.decls.high
  if e.name in ps.pr.enums: ps.pr.err(u, e.t, "There's already an enum " & e.name)
  else: ps.pr.enums[e.name] = e
  for m in e.members:
    ps.pr.members.mgetOrPut(m[0], @[]).add (e, m[1])
  ps.pr.units[u].order.add (topEnum, e.name)

proc topLevel(ps: var Ps) =
  ps.fnDecl = -1
  while not ps.atEnd:
    let t = ps.tk
    if t.isP(";"):
      ps.skipSemi()
      continue
    if t.kind == tkIdent:
      case t.text
      of "func":
        ps.funcDecl()
        continue
      of "struct":
        ps.structDecl()
        continue
      of "enum":
        ps.enumDecl()
        continue
      of "var", "const":
        let s = ps.varStmt(t.text == "const")
        if s.nameT < 0: continue
        let a = ps.pr.an(ps.u)
        a.decls.add Decl(name: s.name, typ: s.tyName, line: a.toks[s.nameT].line, col: a.toks[s.nameT].col)
        a.toks[s.nameT].decl = a.decls.high
        if s.k == sConst:
          if s.name in ps.pr.consts: ps.pr.err(ps.u, s.nameT, "There's already a const " & s.name)
          else: ps.pr.consts[s.name] = ConstD(name: s.name, t: s.nameT, unit: ps.u, st: s)
          ps.pr.units[ps.u].order.add (topConst, s.name)
        else:
          if s.name in ps.pr.globals: ps.pr.err(ps.u, s.nameT, "There's already a variable " & s.name)
          else: ps.pr.globals[s.name] = GlobalD(name: s.name, t: s.nameT, unit: ps.u, st: s)
          ps.pr.units[ps.u].order.add (topGlobal, s.name)
        continue
      else: discard
    ps.err("Outside functions only func, var, const, struct and enum go")
    inc ps.p
    while not ps.atEnd and ps.tk.line == t.line: inc ps.p

# --- types and constants -------------------------------------------------------------------

proc tyNamed(pr: Prog, u, t: int, name: string): Ty =
  case name
  of "int": ty(tyInt)
  of "float": ty(tyFloat)
  of "bool": ty(tyBool)
  of "string": ty(tyString)
  of "void", "": ty(tyVoid)
  else:
    if name in pr.structs: Ty(k: tyStruct, s: name)
    elif name in pr.enums: ty(tyInt)
    else:
      pr.err(u, t, "Unknown type " & name & " (int, float, bool, string, or a struct or enum)")
      ty(tyAny)

proc flat(pr: Prog, t: Ty, seen: var HashSet[string]): seq[(string, Ty)] =
  ## A value's scalar parts: suffix ("__x", "__pos__y") and type.
  if t.k != tyStruct: return @[("", t)]
  if t.s in seen or t.s notin pr.structs: return @[]
  seen.incl t.s
  for f in pr.structs[t.s].fields:
    for (s, ft) in pr.flat(f.ty, seen): result.add ("__" & f.name & s, ft)
  seen.excl t.s

proc flat(pr: Prog, t: Ty): seq[(string, Ty)] =
  var seen: HashSet[string]
  pr.flat(t, seen)

proc fmtFloat(f: float): string =
  result = formatFloat(f, ffDecimal, 7)
  result.trimZeros()
  if '.' notin result: result.add ".0"
  if result.startsWith("-0.") and result.allCharsInSet({'-', '0', '.'}): result = "0.0"

proc cvText(c: CV, asArg = false): string =
  case c.ty.k
  of tyInt, tyAny: $c.i
  of tyFloat: fmtFloat(c.f)
  of tyBool: (if asArg: (if c.i != 0: "true" else: "false") else: $c.i)
  of tyString, tyWord: "\"" & c.s & "\""
  else: "0"

proc cvNum(c: CV): float = (if c.ty.k == tyFloat: c.f else: c.i.float)

# --- lowering ------------------------------------------------------------------------------

type
  SlotK = enum slTemp, slLocal, slHeld
  Slot = object
    ty: TyK                     ## tyInt (bools too), tyFloat or tyString.
    kind: SlotK                 ## slHeld: a temp kept past its statement (a block's flag).
    busy: bool
    hint: string
    name: string
  Local = object
    ty: Ty
    parts: seq[string]
    slots: seq[int]
    isConst: bool
    cv: CV
    tok: int
  FrameK = enum fkFunc, fkIf, fkCase
  Frame = object
    slot: int
    kind: FrameK
  Val = object
    ty: Ty
    parts: seq[string]
    c: bool                     ## A constant (cv).
    cv: CV
    raw: bool                   ## A real BSL bool variable: read it through an int.
  Cx = object
    pr: Prog
    f: Fn
    u: int
    slots: seq[Slot]
    code: seq[string]
    scopes: seq[Table[string, Local]]
    frames: seq[Frame]
    rv: seq[string]             ## Where an early return puts the value.
    retGlobals: seq[string]     ## A struct's return: globals the caller reads.
    paramNames: seq[string]
    probe: bool
    calls: seq[(int, Table[string, string])]   ## Calls and the locals they see (for the argument check).

proc sl(i: int): string = "\x01" & $i & "\x01"

proc storeK(t: Ty): TyK =
  case t.k
  of tyFloat: tyFloat
  of tyString, tyWord: tyString
  else: tyInt

proc defaultText(k: TyK): string =
  case k
  of tyFloat: "0.0"
  of tyString: "\"\""
  else: "0"

proc alloc(cx: var Cx, k: TyK, kind: SlotK, hint = ""): int =
  ## A slot for a value: a free one of that type (not a local's: they keep their names).
  if kind != slLocal:
    for i, s in cx.slots:
      if not s.busy and s.kind != slLocal and s.ty == k:
        cx.slots[i].busy = true
        cx.slots[i].kind = kind
        return i
  cx.slots.add Slot(ty: k, kind: kind, busy: true, hint: hint)
  cx.slots.high

proc temp(cx: var Cx, t: Ty): string = sl(cx.alloc(storeK(t), slTemp))
proc slotOf(part: string): int =
  if part.len > 2 and part[0] == '\x01' and part[^1] == '\x01':
    try: return parseInt(part[1 ..< ^1])
    except ValueError: discard
  -1
proc isTemp(cx: Cx, part: string): bool =
  let i = slotOf(part)
  i >= 0 and cx.slots[i].kind != slLocal
proc release(cx: var Cx, i: int) =
  if i >= 0: cx.slots[i].busy = false
proc endStmt(cx: var Cx) =
  for s in cx.slots.mitems:
    if s.kind == slTemp: s.busy = false

proc emit(cx: var Cx, g: int, s: string) =
  if g < 0: cx.code.add "\t" & s & ";"
  else: cx.code.add "\tif (" & sl(g) & ") " & s & ";"

proc err(cx: Cx, e: Ex, msg: string, error = true) = cx.pr.errSpan(cx.u, e, msg, error)
proc errT(cx: Cx, t: int, msg: string, error = true) = cx.pr.err(cx.u, t, msg, error)
proc sem(cx: Cx, t: int, s: Sem) = cx.pr.setSem(cx.u, t, s)

proc constVal(c: CV): Val = Val(ty: c.ty, parts: @[cvText(c)], c: true, cv: c)
proc intVal(i: int): Val = constVal(CV(ty: ty(tyInt), i: i))

proc constOf(pr: Prog, d: ConstD): CV

proc foldConst(pr: Prog, u: int, e: Ex): (bool, CV) =
  ## The value of a constant expression (literals, consts, enum members, + - and comparisons).
  if e == nil: return
  case e.k
  of eInt: return (true, CV(ty: ty(tyInt), i: e.iv))
  of eFloat: return (true, CV(ty: ty(tyFloat), f: e.fv))
  of eStr: return (true, CV(ty: ty(tyString), s: e.sv))
  of eBool: return (true, CV(ty: ty(tyBool), i: e.iv))
  of eName:
    if e.sv in pr.consts:
      pr.setSem(u, e.t, semGlobal)
      return (true, pr.constOf(pr.consts[e.sv]))
    elif e.sv in pr.members and pr.members[e.sv].len == 1:
      pr.setSem(u, e.t, semGlobal)
      return (true, CV(ty: ty(tyInt), i: pr.members[e.sv][0][1]))
  of eField:
    let b = e.kids[0]
    if b.k == eName and b.sv in pr.enums:
      pr.setSem(u, b.t, semType)
      pr.setSem(u, e.t, semGlobal)
      for m in pr.enums[b.sv].members:
        if m[0] == e.sv: return (true, CV(ty: ty(tyInt), i: m[1]))
  of eUn:
    let (ok, v) = pr.foldConst(u, e.kids[0])
    if not ok: return
    if e.sv == "-":
      if v.ty.k == tyFloat: return (true, CV(ty: v.ty, f: -v.f))
      if v.ty.k == tyInt: return (true, CV(ty: v.ty, i: -v.i))
      return
    if v.ty.k in {tyInt, tyBool}: return (true, CV(ty: ty(tyBool), i: ord(v.i == 0)))
  of eBin:
    let (oa, a) = pr.foldConst(u, e.kids[0])
    let (ob, b) = pr.foldConst(u, e.kids[1])
    if not (oa and ob): return
    let numeric = a.ty.isNum and b.ty.isNum
    let fl = a.ty.k == tyFloat or b.ty.k == tyFloat
    case e.sv
    of "+", "-":
      if not numeric: return
      if fl:
        let r = if e.sv == "+": a.cvNum + b.cvNum else: a.cvNum - b.cvNum
        return (true, CV(ty: ty(tyFloat), f: r))
      return (true, CV(ty: ty(tyInt), i: (if e.sv == "+": a.i + b.i else: a.i - b.i)))
    of "==", "!=":
      var same = false
      if numeric: same = a.cvNum == b.cvNum
      elif a.ty.isStr and b.ty.isStr: same = a.s == b.s
      else: return
      return (true, CV(ty: ty(tyBool), i: ord(same == (e.sv == "=="))))
    of "<", ">", "<=", ">=":
      if not numeric: return
      let (x, y) = (a.cvNum, b.cvNum)
      let r = case e.sv
        of "<": x < y
        of ">": x > y
        of "<=": x <= y
        else: x >= y
      return (true, CV(ty: ty(tyBool), i: ord(r)))
    of "&&", "||":
      if a.ty.k notin {tyInt, tyBool} or b.ty.k notin {tyInt, tyBool}: return
      let r = if e.sv == "&&": a.i != 0 and b.i != 0 else: a.i != 0 or b.i != 0
      return (true, CV(ty: ty(tyBool), i: ord(r)))
    else: discard
  of eTern:
    let (oc, c) = pr.foldConst(u, e.kids[0])
    if not oc or c.ty.k notin {tyInt, tyBool}: return
    return pr.foldConst(u, if c.i != 0: e.kids[1] else: e.kids[2])
  of eCall: discard

proc constOf(pr: Prog, d: ConstD): CV =
  if d.done: return d.v
  if d.busy:
    pr.err(d.unit, d.t, d.name & "'s value depends on itself")
    return CV(ty: ty(tyInt))
  d.busy = true
  let (ok, v) = pr.foldConst(d.unit, d.st.e)
  d.busy = false
  d.done = true
  if not ok:
    if d.st.e != nil:
      pr.errSpan(d.unit, d.st.e, "A const's value has to be known at Build: numbers, strings, other " &
                 "consts, + and -")
    d.v = CV(ty: ty(tyInt))
    return d.v
  d.v = v
  if d.st.tyName.len > 0:
    let want = pr.tyNamed(d.unit, d.st.tyT, d.st.tyName)
    if want.k == tyFloat and v.ty.k == tyInt: d.v = CV(ty: want, f: v.i.float)
    elif want.k == tyInt and v.ty.k == tyFloat:
      pr.errSpan(d.unit, d.st.e, "This is a float, not an int")
    elif want.k == tyBool and v.ty.k == tyInt: d.v = CV(ty: want, i: ord(v.i != 0))
    elif want.k in {tyInt, tyBool} and v.ty.k in {tyInt, tyBool}: d.v.ty = want
    elif want.k != v.ty.k and not (want.isStr and v.ty.isStr):
      pr.errSpan(d.unit, d.st.e, "This is " & $v.ty & ", not " & $want)
  d.v

# Names and values.

proc lookupLocal(cx: Cx, name: string): (bool, Local) =
  for i in countdown(cx.scopes.high, 0):
    if name in cx.scopes[i]: return (true, cx.scopes[i][name])

proc visibleLocals(cx: Cx): Table[string, string] =
  for sc in cx.scopes:
    for n, l in sc:
      result[n] = (if l.ty.k == tyStruct: l.ty.s else: $l.ty)
  for n, c in cx.pr.consts: result.mgetOrPut(n, $c.v.ty) = $c.v.ty
  for n, _ in cx.pr.members: result.mgetOrPut(n, "int") = "int"

proc plainGlobalTy(pr: Prog, name: string): (bool, Ty) =
  if name in pr.idx.globals and pr.idx.globals[name].file.toLowerAscii.endsWith(".bsl"):
    let t = pr.idx.globals[name].decl.typ
    return (true, case t
      of "float": ty(tyFloat)
      of "bool": ty(tyBool)
      of "string": ty(tyString)
      else: ty(tyInt))

proc isCommand(pr: Prog, name: string): bool = pr.defs != nil and name in pr.defs.commands
proc plainFunc(pr: Prog, name: string): bool =
  name in pr.idx.funcs and name notin pr.funcs and pr.idx.funcs[name].file.toLowerAscii.endsWith(".bsl")

proc callable(pr: Prog, name: string): bool =
  name in pr.funcs or pr.plainFunc(name) or pr.isCommand(name)

proc ex(cx: var Cx, e: Ex, g: int, argCtx = false, dest = ""): Val

proc load(cx: var Cx, g: int, v: Val): Val =
  ## A real bool variable copied into an int (bool to int reads it right).
  if not v.raw: return v
  let t = cx.temp(ty(tyInt))
  cx.emit(g, t & " = " & v.parts[0])
  Val(ty: ty(tyBool), parts: @[t])

proc asFloat(cx: var Cx, g: int, v: Val): Val =
  if v.ty.k == tyFloat: return v
  if v.c: return constVal(CV(ty: ty(tyFloat), f: v.cv.cvNum))
  let t = cx.temp(ty(tyFloat))
  cx.emit(g, t & " = " & v.parts[0])
  Val(ty: ty(tyFloat), parts: @[t])

proc asInt(cx: var Cx, g: int, v: Val): Val =
  if v.ty.k in {tyInt, tyBool, tyAny}: return cx.load(g, v)
  if v.c: return intVal(int(v.cv.f))
  let t = cx.temp(ty(tyInt))
  cx.emit(g, t & " = " & v.parts[0])
  Val(ty: ty(tyInt), parts: @[t])

proc cond(cx: var Cx, e: Ex, g: int, what: string): Val =
  ## A value tested for true: an int or a bool, read cleanly.
  result = cx.load(g, cx.ex(e, g))
  case result.ty.k
  of tyInt, tyBool, tyAny: discard
  of tyFloat: cx.err(e, what & " needs a whole number or a bool, not a float (the game stops the script): " &
                     "compare it, x > 0.0")
  else: cx.err(e, what & " needs a whole number or a bool, not " & $result.ty)

proc truth(cx: var Cx, g: int, v: Val): Val =
  ## v as 0 or 1.
  if v.c: return intVal(ord(v.cv.cvNum != 0))
  if v.ty.k == tyBool: return v
  let t = cx.temp(ty(tyInt))
  cx.emit(g, t & " = " & v.parts[0] & (if v.ty.k == tyFloat: " ne 0.0" else: " ne 0"))
  Val(ty: ty(tyBool), parts: @[t])

proc nameVal(cx: var Cx, e: Ex, argCtx: bool): Val =
  let name = e.sv
  let (isLocal, l) = cx.lookupLocal(name)
  if isLocal:
    cx.sem(e.t, semLocal)
    if l.isConst: return constVal(l.cv)
    return Val(ty: l.ty, parts: l.parts)
  let pr = cx.pr
  if name in pr.consts:
    cx.sem(e.t, semGlobal)
    return constVal(pr.constOf(pr.consts[name]))
  if name in pr.members:
    cx.sem(e.t, semGlobal)
    let ms = pr.members[name]
    if ms.len > 1:
      cx.err(e, name & " is in more than one enum: write " & ms[0][0].name & "." & name)
    return intVal(ms[0][1])
  if name in pr.globals:
    cx.sem(e.t, semGlobal)
    let gd = pr.globals[name]
    var parts: seq[string]
    for (s, _) in pr.flat(gd.ty): parts.add name & s
    return Val(ty: gd.ty, parts: parts)
  let (plain, pt) = pr.plainGlobalTy(name)
  if plain:
    cx.sem(e.t, semGlobal)
    return Val(ty: pt, parts: @[name], raw: pt.k == tyBool)
  if pr.defs != nil and name in pr.defs.variables:
    cx.sem(e.t, semEngineVar)
    let vt = case pr.defs.variables[name].typ
      of btFloat: ty(tyFloat)
      of btBool: ty(tyBool)
      of btString: ty(tyString)
      else: ty(tyInt)
    return Val(ty: vt, parts: @[name], raw: vt.k == tyBool)
  if name in pr.structs or name in pr.enums:
    cx.sem(e.t, semType)
    cx.err(e, name & " is a type, not a value")
    return intVal(0)
  if argCtx:
    if name in pr.funcs or pr.plainFunc(name): cx.sem(e.t, semFunc)
    elif pr.isCommand(name): cx.sem(e.t, semCommand)
    else: cx.sem(e.t, semBareWord)
    return Val(ty: ty(tyWord), parts: @["\"" & name & "\""], c: true, cv: CV(ty: ty(tyWord), s: name))
  cx.sem(e.t, semBareWord)
  cx.err(e, "Unknown name " & name & " (for text, write \"" & name & "\")")
  intVal(0)

proc fieldOf(cx: Cx, e: Ex, base: Val): Val =
  if base.ty.k != tyStruct:
    cx.err(e, "Only a struct has fields: this is " & $base.ty)
    return intVal(0)
  let sd = cx.pr.structs[base.ty.s]
  var fty: Ty
  var found = false
  for f in sd.fields:
    if f.name == e.sv:
      fty = f.ty
      found = true
  if not found:
    cx.err(e, base.ty.s & " has no field " & e.sv)
    return intVal(0)
  cx.sem(e.t, semLocal)
  let parts = cx.pr.flat(base.ty)
  result = Val(ty: fty)
  for k, (s, _) in parts:
    if s == "__" & e.sv or s.startsWith("__" & e.sv & "__"): result.parts.add base.parts[k]

proc fnRetName(f: Fn, suffix: string): string = Prefix & f.name & "_ret" & suffix
proc bodyName(f: Fn): string = (if f.calledFromBsl: Prefix & f.name else: f.name)

proc fnParamTys(cx: Cx, f: Fn): seq[(string, Ty)] =
  for p in f.params:
    for (s, t) in cx.pr.flat(p.ty): result.add (p.name & s, t)

proc callArgs(cx: var Cx, e: Ex, g: int, want: seq[(string, Ty)], isCmd: bool): seq[string] =
  ## Every argument as a plain value (a call inside an argument list breaks the outer call).
  var k = 0
  for a in e.kids:
    var v = cx.ex(a, g, argCtx = true)
    if v.ty.k == tyVoid:
      cx.err(a, "This gives no value")
      v = intVal(0)
    if isCmd and v.ty.k == tyStruct:
      cx.err(a, "A game command takes no struct: pass its fields")
    if not isCmd and k < want.len and v.ty.k != tyStruct:
      # Script arguments promote int to float and bool, not float to int.
      let wt = want[k][1]
      if wt.k == tyInt and v.ty.k == tyFloat: v = cx.asInt(g, v)
      elif wt.k == tyBool and v.ty.k in {tyInt, tyFloat}: v = cx.truth(g, cx.load(g, v))
      elif wt.isStr and not v.ty.isStr and v.ty.k != tyAny:
        cx.err(a, "This should be a string, not " & $v.ty)
      elif wt.isNum and v.ty.isStr:
        cx.err(a, "This should be " & $wt & ", not a string")
    v = cx.load(g, v)
    for p in v.parts:
      if v.c and v.cv.ty.k == tyBool: result.add cvText(v.cv, asArg = true)
      else: result.add p
    k += v.parts.len
  if not isCmd and want.len > 0 and k > want.len and e.kids.len > 0:
    cx.err(e, e.sv & " takes " & $want.len & " value(s), not " & $k)
  if result.len > MaxParams:
    cx.err(e, "More than 8 values: the game skips the call")

proc callExpr(cx: var Cx, e: Ex, g: int, asStmt: bool, how = "", dest = ""): Val =
  ## A call: its value (void, a scalar in a temp, or a struct's parts in temps), or
  ## (how: "fork"/"schedule") the call text for that statement.
  let pr = cx.pr
  let name = e.sv
  cx.calls.add (e.ci, cx.visibleLocals)
  if name in pr.structs:
    cx.sem(e.t, semType)
    if how.len > 0: cx.err(e, "fork and schedule call functions")
    let st = Ty(k: tyStruct, s: name)
    let sd = pr.structs[name]
    if e.kids.len > sd.fields.len: cx.err(e, name & " has " & $sd.fields.len & " field(s)")
    result = Val(ty: st)
    for k, f in sd.fields:
      if k < e.kids.len:
        let v = cx.ex(e.kids[k], g)
        let ft = cx.pr.flat(f.ty)
        if v.ty.k == tyStruct and (f.ty.k != tyStruct or v.ty.s != f.ty.s):
          cx.err(e.kids[k], "This is " & $v.ty & ", not " & $f.ty)
        elif f.ty.k == tyStruct and v.ty.k != tyStruct:
          cx.err(e.kids[k], "This should be a " & $f.ty)
        elif f.ty.isStr != v.ty.isStr and v.ty.k != tyAny and f.ty.k != tyStruct:
          cx.err(e.kids[k], "This should be " & $f.ty)
        var vv = cx.load(g, v)
        if f.ty.k == tyBool and vv.ty.k in {tyInt, tyFloat}: vv = cx.truth(g, vv)
        for j, (s, t) in ft:
          let part = if j < vv.parts.len: vv.parts[j] else: defaultText(storeK(t))
          if vv.c and t.k == tyFloat and vv.cv.ty.k != tyFloat:
            result.parts.add fmtFloat(vv.cv.cvNum)
          elif vv.c or cx.isTemp(part):
            result.parts.add part
          else:
            # A variable: copied, in case the struct being set is the one it comes from.
            let tt = cx.temp(t)
            cx.emit(g, tt & " = " & part)
            result.parts.add tt
      else:
        for (s, t) in cx.pr.flat(f.ty): result.parts.add defaultText(storeK(t))
    return
  var ret = ty(tyVoid)
  var callName = name
  var want: seq[(string, Ty)]
  var isCmd = false
  if name in pr.funcs:
    let f = pr.funcs[name]
    cx.sem(e.t, semFunc)
    ret = f.ret
    want = cx.fnParamTys(f)
    callName = f.bodyName
    if how.len == 0: cx.f.callees.incl name
    if how == "" and f.sleeps and cx.f.ret.k != tyVoid:
      cx.err(e, name & " sleeps: a function that returns a value can't wait (the game stops the script)")
  elif pr.plainFunc(name):
    cx.sem(e.t, semFunc)
    let d = pr.idx.funcs[name].decl
    ret = case d.typ
      of "int": ty(tyInt)
      of "float": ty(tyFloat)
      of "bool": ty(tyBool)
      of "string": ty(tyString)
      else: ty(tyVoid)
    for p in d.params:
      if p[1].len > 0:
        want.add (p[1], case p[0]
          of "float": ty(tyFloat)
          of "bool": ty(tyBool)
          of "string": ty(tyString)
          else: ty(tyInt))
  elif pr.isCommand(name):
    cx.sem(e.t, semCommand)
    isCmd = true
    if how.len > 0: cx.err(e, how & " runs functions of the level, not commands")
    ret = case pr.defs.commands[name].ret
      of btInt: ty(tyInt)
      of btFloat: ty(tyFloat)
      of btBool: ty(tyBool)
      of btString: ty(tyString)
      of btVoid: ty(tyVoid)
    if how.len == 0:
      cx.f.callees.incl name
      if name.endsWith("_block") or "wait" in name: cx.f.sleeps = true
  elif pr.defs == nil or pr.defs.error.len > 0:
    ret = ty(tyAny)
    isCmd = true
  else:
    cx.sem(e.t, semUnknownCall)
    cx.err(e, "Unknown command or function: " & name)
    ret = ty(tyAny)
    isCmd = true
  let args = cx.callArgs(e, g, want, isCmd)
  let text = callName & "(" & args.join(", ") & ")"
  if how.len > 0: return Val(ty: ty(tyVoid), parts: @[text])
  if ret.k == tyVoid or asStmt:
    cx.emit(g, text)
    return Val(ty: ret)
  if ret.k == tyStruct:
    cx.emit(g, text)
    result = Val(ty: ret)
    for (s, t) in pr.flat(ret):
      let tt = cx.temp(t)
      cx.emit(g, tt & " = " & pr.funcs[name].fnRetName(s))
      result.parts.add tt
    return
  let t = if dest.len > 0: dest else: cx.temp(ret)
  cx.emit(g, t & " = " & text)
  Val(ty: ret, parts: @[t])

proc ex(cx: var Cx, e: Ex, g: int, argCtx = false, dest = ""): Val =
  if e == nil: return intVal(0)
  let (isC, cv) = cx.pr.foldConst(cx.u, e)
  if isC and e.k != eName:
    return constVal(cv)
  case e.k
  of eInt, eFloat, eStr, eBool: constVal(cv)
  of eName: cx.nameVal(e, argCtx)
  of eField:
    let b = e.kids[0]
    if b.k == eName and b.sv in cx.pr.enums:
      cx.err(e, cx.pr.enums[b.sv].name & " has no " & e.sv)
      return intVal(0)
    cx.fieldOf(e, cx.ex(b, g))
  of eCall: cx.callExpr(e, g, false, dest = dest)
  of eUn:
    let v = cx.load(g, cx.ex(e.kids[0], g))
    let t = if dest.len > 0: dest else: cx.temp(if e.sv == "!": ty(tyBool) else: v.ty)
    if e.sv == "!":
      if v.ty.k notin {tyInt, tyBool, tyAny}: cx.err(e, "! needs a whole number or a bool, not " & $v.ty)
      cx.emit(g, t & " = " & v.parts[0] & " eq 0")
      return Val(ty: ty(tyBool), parts: @[t])
    if v.ty.k notin {tyInt, tyFloat, tyAny}: cx.err(e, "- needs a number, not " & $v.ty)
    cx.emit(g, t & " = " & (if v.ty.k == tyFloat: "0.0" else: "0") & " - " & v.parts[0])
    Val(ty: v.ty, parts: @[t])
  of eTern:
    # The condition's flag: 0 when the statement doesn't run (g) or c is false.
    let fa = cx.alloc(tyInt, slHeld)
    if g >= 0: cx.emit(-1, sl(fa) & " = 0")
    let c = cx.truth(g, cx.cond(e.kids[0], g, "?:"))
    cx.emit(g, sl(fa) & " = " & c.parts[0])
    let fb = cx.alloc(tyInt, slHeld)
    if g >= 0: cx.emit(-1, sl(fb) & " = 0")
    cx.emit(g, sl(fb) & " = " & sl(fa) & " eq 0")
    let va = cx.ex(e.kids[1], fa)
    var rt = va.ty
    var parts: seq[string]
    proc place(cx: var Cx, v: Val, flag: int, parts: var seq[string], rt: Ty) =
      var w = cx.load(flag, v)
      if rt.k == tyFloat: w = cx.asFloat(flag, w)
      for k in 0 ..< parts.len:
        cx.emit(flag, parts[k] & " = " & (if k < w.parts.len: w.parts[k] else: "0"))
    # b's code goes after a's placing, but its type is needed first.
    let codeA = cx.code
    cx.code.setLen 0
    let vb = cx.ex(e.kids[2], fb)
    let codeB = cx.code
    cx.code = codeA
    if va.ty.k == tyFloat or vb.ty.k == tyFloat:
      if va.ty.isNum and vb.ty.isNum: rt = ty(tyFloat)
    if va.ty.isStr and vb.ty.isStr: rt = ty(tyString)
    if (va.ty.k == tyStruct) != (vb.ty.k == tyStruct) or (va.ty.k == tyStruct and va.ty.s != vb.ty.s) or
       (va.ty.isStr != vb.ty.isStr and va.ty.k != tyAny and vb.ty.k != tyAny):
      cx.err(e, "The two sides of ?: should be the same type (" & $va.ty & ", " & $vb.ty & ")")
    if rt.k in {tyBool, tyAny} and vb.ty.k == tyInt: rt = ty(tyInt)
    for (s, t) in cx.pr.flat(rt): parts.add sl(cx.alloc(storeK(t), slHeld))
    cx.place(va, fa, parts, rt)
    cx.code.add codeB
    cx.place(vb, fb, parts, rt)
    cx.release(fa)
    cx.release(fb)
    # The result slots go back to temps: freed with the statement.
    for p in parts:
      let i = parseInt(p.strip(chars = {'\x01'}))
      cx.slots[i].kind = slTemp
    Val(ty: rt, parts: parts)
  of eBin:
    let op = e.sv
    if op in ["&&", "||"]:
      let r = cx.alloc(tyInt, slHeld)
      if g >= 0: cx.emit(-1, sl(r) & " = 0")
      let a = cx.truth(g, cx.cond(e.kids[0], g, op))
      cx.emit(g, sl(r) & " = " & a.parts[0])
      var flag = r
      var other = -1
      if op == "||":
        other = cx.alloc(tyInt, slHeld)
        if g >= 0: cx.emit(-1, sl(other) & " = 0")
        cx.emit(g, sl(other) & " = " & sl(r) & " eq 0")
        flag = other
      let b = cx.truth(flag, cx.cond(e.kids[1], flag, op))
      cx.emit(flag, sl(r) & " = " & b.parts[0])
      cx.release(other)
      cx.slots[r].kind = slTemp
      return Val(ty: ty(tyBool), parts: @[sl(r)])
    var a = cx.load(g, cx.ex(e.kids[0], g))
    var b = cx.load(g, cx.ex(e.kids[1], g))
    if a.ty.k == tyStruct or b.ty.k == tyStruct:
      cx.err(e, "Structs can't be compared or added: use their fields")
      return intVal(0)
    let bslOp = case op
      of "==": "eq"
      of "!=": "ne"
      else: op
    if op in ["+", "-"]:
      if not (a.ty.isNum and b.ty.isNum):
        cx.err(e, "+ and - take numbers (BSL can't join strings)")
        return intVal(0)
      if a.ty.k == tyFloat or b.ty.k == tyFloat:
        a = cx.asFloat(g, a)
        b = cx.asFloat(g, b)
      let rt = if a.ty.k == tyFloat: ty(tyFloat) else: ty(tyInt)
      let t = if dest.len > 0: dest else: cx.temp(rt)
      cx.emit(g, t & " = " & a.parts[0] & " " & bslOp & " " & b.parts[0])
      return Val(ty: rt, parts: @[t])
    if a.ty.isStr != b.ty.isStr and a.ty.k != tyAny and b.ty.k != tyAny:
      cx.err(e, "A string compares only with a string")
    elif a.ty.isStr and op notin ["==", "!="]:
      cx.err(e, "Strings compare only with == and !=")
    if a.ty.isNum and b.ty.isNum and (a.ty.k == tyFloat or b.ty.k == tyFloat):
      a = cx.asFloat(g, a)
      b = cx.asFloat(g, b)
    let t = if dest.len > 0: dest else: cx.temp(ty(tyBool))
    cx.emit(g, t & " = " & a.parts[0] & " " & bslOp & " " & b.parts[0])
    Val(ty: ty(tyBool), parts: @[t])

# Statements.

proc hasReturn(ss: seq[St]): bool =
  for s in ss:
    if s == nil: continue
    case s.k
    of sReturn: return true
    of sIf, sBlock:
      if hasReturn(s.body) or hasReturn(s.els): return true
    of sSwitch:
      for c in s.cases:
        if hasReturn(c.body): return true
    else: discard

proc lvalue(cx: var Cx, e: Ex): Val =
  case e.k
  of eName:
    let (isLocal, l) = cx.lookupLocal(e.sv)
    if isLocal:
      cx.sem(e.t, semLocal)
      if l.isConst:
        cx.err(e, e.sv & " is a const")
        return Val(ty: ty(tyAny))
      return Val(ty: l.ty, parts: l.parts)
    let pr = cx.pr
    if e.sv in pr.consts or e.sv in pr.members:
      cx.sem(e.t, semGlobal)
      cx.err(e, e.sv & " is a const")
      return Val(ty: ty(tyAny))
    let v = cx.nameVal(e, false)
    if v.c:
      return Val(ty: ty(tyAny))
    return Val(ty: v.ty, parts: v.parts)
  of eField:
    let b = e.kids[0]
    if b.k == eName and b.sv in cx.pr.enums:
      cx.err(e, "An enum member can't be changed")
      return Val(ty: ty(tyAny))
    return cx.fieldOf(e, cx.lvalue(b))
  else:
    cx.err(e, "Only a variable or a field can be set")
    Val(ty: ty(tyAny))

proc assign(cx: var Cx, g: int, target: Val, e: Ex) =
  ## target = e: part by part (BSL's assignment converts numbers right).
  if target.parts.len == 0:
    discard cx.ex(e, g)
    return
  # The last operation can write the target itself (not with && || ?:, which read their
  # result as they go, nor an int into a bool, which needs making 0 or 1).
  let boolish = (e.k == eBin and e.sv in ["==", "!=", "<", ">", "<=", ">="]) or (e.k == eUn and e.sv == "!")
  let dest = if target.ty.k != tyStruct and target.parts.len == 1 and
               (target.ty.k != tyBool or boolish) and
               e.k in {eBin, eUn, eCall} and not (e.k == eBin and e.sv in ["&&", "||"]): target.parts[0] else: ""
  var v = cx.ex(e, g, dest = dest)
  if v.ty.k == tyVoid:
    cx.err(e, "This gives no value")
    return
  if target.ty.k == tyStruct or v.ty.k == tyStruct:
    if target.ty.k != v.ty.k or target.ty.s != v.ty.s:
      cx.err(e, "This is " & $v.ty & ", not " & $target.ty)
      return
  elif target.ty.isStr != v.ty.isStr and target.ty.k != tyAny and v.ty.k != tyAny:
    cx.err(e, "This is " & $v.ty & ", not " & $target.ty)
    return
  if dest.len > 0 and v.parts.len == 1 and v.parts[0] == dest: return
  v = cx.load(g, v)
  if target.ty.k == tyBool and v.ty.k in {tyInt, tyFloat}: v = cx.truth(g, v)
  for k, p in target.parts:
    if k < v.parts.len and p != v.parts[k]: cx.emit(g, p & " = " & v.parts[k])

proc lowerStmts(cx: var Cx, ss: seq[St], g: int)


proc declareLocal(cx: var Cx, s: St, g: int) =
  if s.nameT < 0: return
  if s.name in cx.scopes[^1]:
    cx.errT(s.nameT, s.name & " is already declared here")
    return
  if s.name.startsWith("f") and s.name.len > 1 and s.name[1] in Digits:
    cx.errT(s.nameT, "A name of f and a digit reads as a number in the game (f60 is 60): rename it")
  cx.sem(s.nameT, semLocal)
  if s.k == sConst:
    var d = ConstD(name: s.name, t: s.nameT, unit: cx.u, st: s)
    cx.scopes[^1][s.name] = Local(ty: cx.pr.constOf(d).ty, isConst: true, cv: cx.pr.constOf(d), tok: s.nameT)
    return
  var t: Ty
  var v: Val
  var have = false
  if s.tyName.len > 0:
    t = cx.pr.tyNamed(cx.u, s.tyT, s.tyName)
  elif s.e != nil:
    v = cx.ex(s.e, g)
    have = true
    t = v.ty
    if t.k == tyWord: t = ty(tyString)
    if t.k == tyVoid:
      cx.err(s.e, "This gives no value to take the type of")
      t = ty(tyInt)
  var l = Local(ty: t, tok: s.nameT)
  for (suf, pt) in cx.pr.flat(t):
    let i = cx.alloc(storeK(pt), slLocal, s.name & suf)
    l.slots.add i
    l.parts.add sl(i)
  if have:
    let w = cx.load(g, v)
    for k, p in l.parts:
      if k < w.parts.len: cx.emit(g, p & " = " & w.parts[k])
  elif s.e != nil:
    cx.assign(g, Val(ty: t, parts: l.parts), s.e)
  else:
    for k, i in l.slots: cx.emit(g, l.parts[k] & " = " & defaultText(cx.slots[i].ty))
  cx.scopes[^1][s.name] = l

proc exitFrames(cx: var Cx, g: int, upTo: FrameK) =
  ## Clears the flags of the blocks being left (the innermost last: it guards these lines).
  var k = cx.frames.high
  while k >= 0 and cx.frames[k].kind != upTo: dec k
  if k < 0: k = 0
  for j in k .. cx.frames.high:
    if cx.frames[j].slot != g: cx.emit(g, sl(cx.frames[j].slot) & " = 0")
  if g >= 0: cx.emit(g, sl(g) & " = 0")

proc lowerStmt(cx: var Cx, s: St, g: int) =
  if s == nil: return
  case s.k
  of sBlock:
    cx.scopes.add initTable[string, Local]()
    cx.lowerStmts(s.body, g)
    for _, l in cx.scopes[^1]:
      for i in l.slots: cx.release(i)
    discard cx.scopes.pop
  of sVar, sConst:
    cx.declareLocal(s, g)
    cx.endStmt()
  of sAssign:
    let t = cx.lvalue(s.lhs)
    cx.assign(g, t, s.e)
    cx.endStmt()
  of sExpr:
    if s.e.k != eCall:
      cx.err(s.e, "This does nothing: a statement is a call, an assignment or a keyword")
    else:
      if s.e.sv in cx.pr.structs: cx.err(s.e, "This does nothing")
      discard cx.callExpr(s.e, g, true)
    cx.endStmt()
  of sSleep:
    if cx.f.ret.k != tyVoid:
      cx.errT(s.t, "A function that returns a value can't sleep (the game stops the script)")
    cx.f.sleeps = true
    let v = cx.asInt(g, cx.ex(s.e, g))
    cx.emit(g, "sleep(" & v.parts[0] & ")")
    cx.endStmt()
  of sFork, sSchedule:
    let what = if s.k == sFork: "fork" else: "schedule"
    let c = cx.callExpr(s.e, g, true, how = what)
    var text = what & " " & c.parts[0]
    if s.k == sSchedule:
      let a = cx.asInt(g, cx.ex(s.e2, g))
      if s.repeat:
        let b = cx.asInt(g, cx.ex(s.e3, g))
        text.add " repeat " & a.parts[0] & " every " & b.parts[0]
      else: text.add " at " & a.parts[0]
    cx.emit(g, text)
    cx.endStmt()
  of sIf:
    let (isC, cv) = cx.pr.foldConst(cx.u, s.e)
    if isC and cv.ty.k in {tyInt, tyBool}:
      discard cx.cond(s.e, g, "if")
      let taken = if cv.i != 0: s.body else: s.els
      cx.scopes.add initTable[string, Local]()
      cx.lowerStmts(taken, g)
      for _, l in cx.scopes[^1]:
        for i in l.slots: cx.release(i)
      discard cx.scopes.pop
      return
    let r = cx.alloc(tyInt, slHeld)
    if g >= 0: cx.emit(-1, sl(r) & " = 0")
    let c = cx.cond(s.e, g, "if")
    cx.emit(g, sl(r) & " = " & c.parts[0])
    var el = -1
    if s.hasElse:
      el = cx.alloc(tyInt, slHeld)
      if g >= 0: cx.emit(-1, sl(el) & " = 0")
      cx.emit(g, sl(el) & " = " & sl(r) & " eq 0")
    cx.endStmt()
    for (body, flag) in [(s.body, r), (s.els, el)]:
      if flag < 0: continue
      cx.frames.add Frame(slot: flag, kind: fkIf)
      cx.scopes.add initTable[string, Local]()
      cx.lowerStmts(body, flag)
      for _, l in cx.scopes[^1]:
        for i in l.slots: cx.release(i)
      discard cx.scopes.pop
      discard cx.frames.pop
    cx.release(r)
    cx.release(el)
  of sSwitch:
    let v0 = cx.load(g, cx.ex(s.e, g))
    if v0.ty.k notin {tyInt, tyBool, tyString, tyWord, tyAny}:
      cx.err(s.e, "switch takes a whole number or a string, not " & $v0.ty)
    let isStr = v0.ty.isStr
    let tv = cx.alloc(if isStr: tyString else: tyInt, slHeld)
    cx.emit(g, sl(tv) & " = " & v0.parts[0])
    cx.endStmt()
    var hasDefault = false
    for c in s.cases:
      if c.isDefault:
        if hasDefault: cx.errT(c.t, "A switch has one default")
        hasDefault = true
    let m = if hasDefault: cx.alloc(tyInt, slHeld) else: -1
    if m >= 0: cx.emit(-1, sl(m) & " = 0")
    let flag = cx.alloc(tyInt, slHeld)
    var seen: seq[CV]
    proc runCase(cx: var Cx, c: CaseB, flag: int) =
      cx.frames.add Frame(slot: flag, kind: fkCase)
      cx.scopes.add initTable[string, Local]()
      cx.lowerStmts(c.body, flag)
      for _, l in cx.scopes[^1]:
        for i in l.slots: cx.release(i)
      discard cx.scopes.pop
      discard cx.frames.pop
    for c in s.cases:
      if c.isDefault: continue
      if g >= 0: cx.emit(-1, sl(flag) & " = 0")
      for k, ve in c.vals:
        let (ok, cv) = cx.pr.foldConst(cx.u, ve)
        if not ok:
          cx.err(ve, "A case value has to be known at Build: a number, a string, a const or an enum member")
          continue
        if cv.ty.isStr != isStr and v0.ty.k != tyAny:
          cx.err(ve, "This case is " & $cv.ty & ", the switch " & $v0.ty)
        for o in seen:
          if (isStr and o.s == cv.s) or (not isStr and o.cvNum == cv.cvNum):
            cx.err(ve, "This value already has a case")
        seen.add cv
        let lit = cvText(if cv.ty.k == tyBool: CV(ty: ty(tyInt), i: cv.i) else: cv)
        if k == 0: cx.emit(g, sl(flag) & " = " & sl(tv) & " eq " & lit)
        else:
          let t = cx.temp(ty(tyInt))
          cx.emit(g, t & " = " & sl(tv) & " eq " & lit)
          cx.emit(g, sl(flag) & " = " & sl(flag) & " or " & t)
      cx.endStmt()
      if m >= 0: cx.emit(flag, sl(m) & " = 1")
      cx.runCase(c, flag)
    for c in s.cases:
      if not c.isDefault: continue
      if g >= 0: cx.emit(-1, sl(flag) & " = 0")
      cx.emit(g, sl(flag) & " = " & sl(m) & " eq 0")
      cx.runCase(c, flag)
    cx.release(tv)
    cx.release(m)
    cx.release(flag)
  of sBreak:
    var inCase = false
    for f in cx.frames:
      if f.kind == fkCase: inCase = true
    if not inCase:
      cx.errT(s.t, "break leaves a switch case: there's none around it (BSL has no loops)")
      return
    cx.exitFrames(g, fkCase)
  of sReturn:
    if s.e != nil and cx.f.ret.k == tyVoid:
      cx.err(s.e, cx.f.name & " returns nothing: give it a type, func int " & cx.f.name & "(...)")
    if s.e == nil and cx.f.ret.k != tyVoid:
      cx.errT(s.t, cx.f.name & " returns " & $cx.f.ret & ": say which, return x")
    if s.e != nil and cx.f.ret.k != tyVoid:
      cx.assign(g, Val(ty: cx.f.ret, parts: cx.rv), s.e)
    cx.endStmt()
    cx.exitFrames(g, fkFunc)

proc lowerStmts(cx: var Cx, ss: seq[St], g: int) =
  for s in ss: cx.lowerStmt(s, g)

proc localName(cx: Cx, hint: string, taken: var HashSet[string]): string =
  var base = hint
  if base.len == 0 or base in cx.pr.usedNames or base.startsWith(Prefix) or base in Keywords or
     base in BslxWords:
    base = Prefix & hint
  result = base
  var n = 2
  while result in taken:
    result = base & "_" & $n
    inc n
  taken.incl result

proc paramDecl(t: TyK): string =
  case t
  of tyFloat: "float"
  of tyString: "string"
  else: "int"

proc retDecl(t: Ty): string =
  case t.k
  of tyVoid, tyStruct: "void"
  of tyFloat: "float"
  of tyString: "string"
  else: "int"

proc splitGuard(line: string): (string, string) =
  ## "\tif (g) stmt;" -> ("g", "stmt"); "\tstmt;" -> ("", "stmt").
  var t = line.strip(trailing = false)
  if t.endsWith(";"): t.setLen t.len - 1
  if t.startsWith("if ("):
    let e = t.find(") ")
    if e > 0 and slotOf(t[4 ..< e]) >= 0: return (t[4 ..< e], t[e + 2 .. ^1])
  ("", t)

proc joinGuard(g, s: string): string =
  if g.len == 0: "\t" & s & ";" else: "\tif (" & g & ") " & s & ";"

proc readsLater(code: seq[string], from0: int, t: string): bool =
  ## Whether the temp t is read from line from0 on before it's set again.
  for j in from0 ..< code.len:
    if t notin code[j]: continue
    let (g, st) = splitGuard(code[j])
    if g != t and st.startsWith(t & " = ") and t notin st[t.len + 3 .. ^1]: return false
    return true
  false

proc peephole(code: seq[string], slots: seq[Slot]): seq[string] =
  ## t = E; x = t  ->  x = E (same guard, t read nowhere after), and t = E; return t -> return E.
  result = code
  var i = 0
  while i + 1 < result.len:
    let (g1, s1) = splitGuard(result[i])
    let (g2, s2) = splitGuard(result[i + 1])
    let eq = s1.find(" = ")
    # x = A; x = B (A calls nothing, B doesn't read x, the second always runs): the first is dead.
    let eqB = s2.find(" = ")
    if eq > 0 and eqB > 0 and g2.len == 0 and s1[0 ..< eq] == s2[0 ..< eqB] and
       slotOf(s1[0 ..< eq]) >= 0 and s1[0 ..< eq] notin s2[eqB + 3 .. ^1] and '(' notin s1[eq + 3 .. ^1]:
      result.delete(i)
      continue
    if eq > 0 and g1 == g2:
      let t = s1[0 ..< eq]
      let ti = slotOf(t)
      if ti >= 0 and slots[ti].kind != slLocal and t != g1:
        if s2 == "return " & t and g2.len == 0 and not result.readsLater(i + 2, t):
          result[i] = joinGuard("", "return " & s1[eq + 3 .. ^1])
          result.delete(i + 1)
          continue
        let eq2 = s2.find(" = ")
        if eq2 > 0 and s2[eq2 + 3 .. ^1] == t and s2[0 ..< eq2] != t and s2[0 ..< eq2] != g1 and
           not result.readsLater(i + 2, t):
          result[i] = joinGuard(g1, s2[0 ..< eq2] & " = " & s1[eq + 3 .. ^1])
          result.delete(i + 1)
          if i > 0: dec i
          continue
    inc i

proc invertCond(e: Ex): Ex =
  ## !e, written without the extra operation where it can be (a < b -> a >= b, !x -> x).
  const Inverse = {"==": "!=", "!=": "==", "<": ">=", ">=": "<", ">": "<=", "<=": ">"}
  if e.k == eBin:
    for (op, inv) in Inverse:
      if e.sv == op: return Ex(k: eBin, t: e.t, a: e.a, z: e.z, sv: inv, kids: e.kids)
  if e.k == eUn and e.sv == "!": return e.kids[0]
  Ex(k: eUn, t: e.t, a: e.a, z: e.z, sv: "!", kids: @[e])

proc lowerFunc(pr: Prog, f: Fn) =
  var cx = Cx(pr: pr, f: f, u: f.unit)
  cx.scopes.add initTable[string, Local]()
  var userParams: seq[(string, string)]   # type, name
  for p in f.params:
    if p.name in cx.scopes[0]: pr.err(f.unit, p.t, "Two arguments named " & p.name)
    var l = Local(ty: p.ty, tok: p.t)
    for (s, t) in pr.flat(p.ty):
      l.parts.add p.name & s
      userParams.add (paramDecl(storeK(t)), p.name & s)
    cx.scopes[0][p.name] = l
  if userParams.len > MaxParams:
    pr.err(f.unit, f.t, "More than 8 values in the arguments (structs count each field): the game " &
           "can't call it")
  let needsFlag = block:
    var nf = false
    for k, s in f.body:
      if s == nil: continue
      if s.k == sReturn and k == f.body.high: continue
      if s.k == sReturn or hasReturn(@[s]): nf = true
    nf
  let wrapped = f.calledFromBsl
  var top = -1
  if needsFlag:
    top = cx.alloc(tyInt, slHeld)
    cx.emit(-1, sl(top) & " = 1")
    cx.frames.add Frame(slot: top, kind: fkFunc)
  if f.ret.k == tyStruct:
    for (s, _) in pr.flat(f.ret): cx.rv.add f.fnRetName(s)
  elif f.ret.k != tyVoid:
    if needsFlag:
      let r = cx.alloc(storeK(f.ret), slHeld)
      cx.rv.add sl(r)
      cx.emit(-1, sl(r) & " = " & defaultText(storeK(f.ret)))
  var guard = -1
  var returned = false
  for k, s in f.body:
    if s == nil: continue
    if s.k == sReturn and k == f.body.high and not needsFlag:
      returned = true
      if s.e == nil:
        if f.ret.k != tyVoid: pr.err(f.unit, s.t, f.name & " returns " & $f.ret & ": say which, return x")
        continue
      if f.ret.k == tyVoid:
        cx.err(s.e, f.name & " returns nothing: give it a type, func int " & f.name & "(...)")
        continue
      if f.ret.k == tyStruct:
        cx.assign(-1, Val(ty: f.ret, parts: cx.rv), s.e)
        continue
      var v = cx.load(-1, cx.ex(s.e, -1))
      if v.ty.k == tyStruct or v.ty.isStr != f.ret.isStr and v.ty.k != tyAny:
        cx.err(s.e, "This is " & $v.ty & ", " & f.name & " returns " & $f.ret)
      if f.ret.k == tyInt and v.ty.k == tyFloat: v = cx.asInt(-1, v)
      if f.ret.k == tyBool and v.ty.k in {tyInt, tyFloat}: v = cx.truth(-1, v)
      if f.ret.k == tyFloat and v.ty.k != tyFloat: v = cx.asFloat(-1, v)
      if wrapped:
        cx.emit(-1, f.fnRetName("") & " = " & v.parts[0])
        cx.code.add "\treturn " & f.fnRetName("") & ";"
      else:
        cx.code.add "\treturn " & v.parts[0] & ";"
      continue
    if top >= 0 and s.k == sIf and not s.hasElse and s.body.len == 1 and s.body[0] != nil and
       s.body[0].k == sReturn and s.body[0].e == nil:
      # A guard clause (if (c) return): the function's run flag becomes !c at once.
      let c = cx.cond(invertCond(s.e), guard, "if")
      cx.emit(guard, sl(top) & " = " & c.parts[0])
      cx.endStmt()
      guard = top
      continue
    cx.lowerStmt(s, guard)
    if s.k == sReturn or hasReturn(@[s]):
      guard = top
      if s.k == sReturn: returned = true
  if f.ret.k notin {tyVoid, tyStruct} and needsFlag:
    if wrapped:
      cx.emit(-1, f.fnRetName("") & " = " & cx.rv[0])
      cx.code.add "\treturn " & f.fnRetName("") & ";"
    else: cx.code.add "\treturn " & cx.rv[0] & ";"
  elif f.ret.k notin {tyVoid, tyStruct} and not returned:
    pr.err(f.unit, f.t, f.name & " never returns its " & $f.ret & ": end it with return x")
  cx.code = peephole(cx.code, cx.slots)
  # Slots the code still uses, in their first use's order.
  var used: seq[int]
  var seenSlot: HashSet[int]
  for line in cx.code:
    var k = 0
    while k < line.len:
      if line[k] == '\x01':
        let e = line.find('\x01', k + 1)
        let i = parseInt(line[k + 1 ..< e])
        if i notin seenSlot:
          seenSlot.incl i
          used.add i
        k = e + 1
      else: inc k
  # Where each lives: a parameter while there's room, else a global of the function.
  var room = MaxParams - userParams.len
  var hidden: seq[(string, string)]
  if f.name == "main":
    # The engine runs it once; Build finds main(void) to add the level's fog and music to it.
    room = 0
  elif userParams.len == 0 and used.len > 0:
    # A callback (a character's or a trigger volume's) passes a name: keep it out of the slots.
    hidden.add ("string", Prefix & "name")
    dec room
  var taken: HashSet[string]
  for p in userParams: taken.incl p[1]
  taken.incl Prefix & "name"
  var globalsText = ""
  var tn = 0
  var spilled = 0
  for k, i in used:
    var n: string
    if cx.slots[i].kind == slLocal: n = cx.localName(cx.slots[i].hint, taken)
    else:
      inc tn
      n = Prefix & $tn
      taken.incl n
    if k < room:
      cx.slots[i].name = n
      hidden.add (paramDecl(cx.slots[i].ty), n)
    else:
      inc spilled
      cx.slots[i].name = Prefix & f.name & "_" & n.replace(Prefix, "")
      globalsText.add "var " & paramDecl(cx.slots[i].ty) & " " & cx.slots[i].name & " = " &
                      defaultText(cx.slots[i].ty) & ";\n"
  if spilled > 0 and f.sleeps and f.name != "main":
    pr.err(f.unit, f.t, f.name & " keeps " & $spilled & " value(s) in globals (past the 8 arguments " &
           "a function has): two scripts running it at once, while it sleeps, share them. Split it " &
           "into smaller functions", error = false)
  if f.ret.k == tyStruct:
    for (s, t) in pr.flat(f.ret):
      globalsText.add "var " & paramDecl(storeK(t)) & " " & f.fnRetName(s) & " = " & defaultText(storeK(t)) & ";\n"
  if wrapped and f.ret.k notin {tyVoid, tyStruct}:
    globalsText.add "var " & retDecl(f.ret) & " " & f.fnRetName("") & " = " & defaultText(storeK(f.ret)) & ";\n"
  var body = cx.code.join("\n")
  for i in used: body = body.replace(sl(i), cx.slots[i].name)
  var ps: seq[string]
  for p in userParams & hidden: ps.add p[0] & " " & p[1]
  let header = "func " & retDecl(f.ret) & " " & f.bodyName & "(" & (if ps.len == 0: "void" else: ps.join(", ")) & ")"
  var text = header & "\n{\n" & body & (if body.len > 0: "\n" else: "") & "}\n"
  if wrapped:
    # Plain .bsl calls it: when that script declared a var, skipped assignments would run
    # here too. The probe sees it (a skipped assignment ran) and then runs the body in a
    # fresh script through fork (it runs at once, and with the leak off).
    pr.probeUsed = true
    var up: seq[string]
    for p in userParams: up.add p[0] & " " & p[1]
    var args: seq[string]
    for p in userParams: args.add p[1]
    let call = f.bodyName & "(" & args.join(", ") & ")"
    var w = "func " & retDecl(f.ret) & " " & f.name & "(" & (if up.len == 0: "void" else: up.join(", ")) & ")\n{\n"
    w.add "\t" & Prefix & "probe = 0;\n\tif (0 eq 1) " & Prefix & "probe = 1;\n"
    w.add "\tif (" & Prefix & "probe) fork " & call & ";\n"
    if f.ret.k notin {tyVoid, tyStruct}:
      w.add "\tif (" & Prefix & "probe eq 0) " & f.fnRetName("") & " = " & call & ";\n"
      w.add "\treturn " & f.fnRetName("") & ";\n}\n"
    else:
      w.add "\tif (" & Prefix & "probe eq 0) " & call & ";\n}\n"
    text = w & "\n" & text
  f.outText = text
  f.globalsText = globalsText
  f.lowered = true
  for (ci, locals) in cx.calls:
    if ci < 0: continue
    let c = pr.an(f.unit).calls[ci]
    if pr.isCommand(c.name) or pr.plainFunc(c.name):
      checkCall(pr.an(f.unit), ci, pr.defs, pr.idx, locals)

# --- the game's word table and tokens ---------------------------------------------------------

proc gameLexemes*(text: string): seq[string] =
  ## The words Oni's lexer (0x47dac0) keeps for a script file, as it stores them.
  var i = 0
  let n = text.len
  while i < n:
    let c = text[i]
    inc i
    if c in Whitespace: continue
    if c == 'f' and i < n and text[i] in Digits:
      var s = ""
      while i < n and text[i] in Digits + {'.'}:
        s.add text[i]
        inc i
      result.add s
      continue
    if c in IdStart:
      var s = $c
      while i < n and text[i] in IdChar:
        s.add text[i]
        inc i
      if s == "true": s = "1"
      elif s == "false": s = "0"
      result.add s[0 ..< min(s.len, 256)]
      continue
    if c in Digits or c == '.' or (c == '-' and i < n and text[i] in Digits):
      var s = $c
      while i < n and text[i] in Digits + {'.', '-'}:
        s.add text[i]
        inc i
      result.add s[0 ..< min(s.len, 256)]
      continue
    if c == '"':
      var s = ""
      while i < n and text[i] notin {'"', '\r', '\n'}:
        s.add text[i]
        inc i
      if i < n and text[i] == '"': inc i
      result.add s[0 ..< min(s.len, 256)]
      continue
    if c == '#':
      while i < n and text[i] notin {'\r', '\n'}: inc i
      continue
    if c in {'<', '>'} and i < n and text[i] == '=':
      result.add $c & $c
      inc i
      continue
    result.add $c

proc lexemeBytes*(files: seq[(string, string)]): int =
  ## The bytes a level's scripts take in the game's shared 32 KB word table: every distinct
  ## word once, with its file names (file name, text).
  var all: HashSet[string]
  for (name, text) in files:
    all.incl name
    for s in gameLexemes(text): all.incl s
  result = 1
  for s in all:
    if s.len > 0: result += s.len + 1

# --- the whole level ---------------------------------------------------------------------------

type
  BslxSource* = object
    path*: string
    lines*: seq[string]
  BslxOut* = object
    path*: string               ## The .bslx.
    an*: Analysis               ## Its tokens, calls, declarations and problems.
    files*: seq[(string, string)]   ## The .bsl files it becomes (name, text).
  BslxResult* = object
    units*: seq[BslxOut]
    errors*: int

proc callsFromPlain(plain: seq[(string, seq[string])], names: HashSet[string]): HashSet[string] =
  ## The .bslx functions plain .bsl may call directly: any use of the name not after
  ## fork, schedule or func (a fresh script, or the declaration). One too many only
  ## costs that function a probe.
  for (_, lines) in plain:
    var prev = ""
    for t in lexBsl(lines):
      if t.kind == tkComment: continue
      if t.kind == tkIdent and t.text in names and prev notin ["fork", "schedule", "func"]:
        result.incl t.text
      prev = t.text

proc depthOf(pr: Prog, name: string, memo: var Table[string, int], busy: var HashSet[string]): int =
  if name notin pr.funcs: return 1
  if name in memo: return memo[name]
  if name in busy: return MaxDepth + 1
  busy.incl name
  var d = 0
  for c in pr.funcs[name].callees: d = max(d, pr.depthOf(c, memo, busy))
  busy.excl name
  result = 1 + d + (if pr.funcs[name].calledFromBsl: 1 else: 0)
  memo[name] = result

proc scanNames(pr: Prog) =
  ## The names a local can't take in the output.
  for n in pr.funcs.keys: pr.usedNames.incl n
  for n in pr.globals.keys: pr.usedNames.incl n
  for n in pr.idx.funcs.keys: pr.usedNames.incl n
  for n in pr.idx.globals.keys: pr.usedNames.incl n
  if pr.defs != nil:
    for n in pr.defs.commands.keys: pr.usedNames.incl n
    for n in pr.defs.variables.keys: pr.usedNames.incl n

proc compileBslx*(srcs: seq[BslxSource], plain: seq[(string, seq[string])], defs: BslDefs,
                  idx: ProjectIndex): BslxResult =
  ## Every .bslx of a level together (BSL names are global): problems per file, and the
  ## plain .bsl each becomes. plain: the level's .bsl files (path, lines), to see which
  ## .bslx functions they call and to count the game's word table.
  let pr = Prog(defs: defs, idx: idx)
  for s in srcs:
    var u = Unit(path: s.path, lines: s.lines, an: Analysis(toks: lexBslx(s.lines)))
    for i, t in u.an.toks:
      if t.kind == tkComment: u.an.toks[i].sem = semComment
      else: u.sig.add i
    pr.units.add u
  for u in 0 ..< pr.units.len:
    var ps = Ps(pr: pr, u: u, fnDecl: -1)
    ps.topLevel()
  # Names across files and kinds.
  var owner: Table[string, string]
  proc claim(pr: Prog, name, kind: string, u, t: int) =
    if name in owner and owner[name] != kind:
      pr.err(u, t, name & " is already a " & owner[name])
    else: owner[name] = kind
    if name.startsWith(Prefix): pr.err(u, t, "Names starting with " & Prefix & " are Build's own")
    if name.len > 1 and name[0] == 'f' and name[1] in Digits:
      pr.err(u, t, "A name of f and a digit reads as a number in the game (f60 is 60): rename it")
  for n, f in pr.funcs: pr.claim(n, "function", f.unit, f.t)
  for n, g in pr.globals: pr.claim(n, "variable", g.unit, g.t)
  for n, c in pr.consts: pr.claim(n, "const", c.unit, c.t)
  for n, s in pr.structs: pr.claim(n, "struct", s.unit, s.t)
  for n, e in pr.enums: pr.claim(n, "enum", e.unit, e.t)
  for n, f in pr.funcs:
    if pr.plainFunc(n) or (n in idx.funcs and idx.funcs[n].file.toLowerAscii.endsWith(".bsl")):
      pr.err(f.unit, f.t, "A .bsl file of the level has a function " & n & " too (the game drops the later file)")
  # Types.
  for n, s in pr.structs:
    for f in s.fields.mitems:
      f.ty = pr.tyNamed(s.unit, f.tyT, f.tyName)
      if f.ty.k == tyVoid: pr.err(s.unit, f.tyT, "A field can't be void")
    var seen: HashSet[string]
    proc cyc(pr: Prog, t: string, seen: var HashSet[string]): bool =
      if t in seen: return true
      seen.incl t
      for f in pr.structs[t].fields:
        if f.ty.k == tyStruct and f.ty.s in pr.structs and pr.cyc(f.ty.s, seen): return true
      seen.excl t
    if pr.cyc(n, seen): pr.err(s.unit, s.t, s.name & " contains itself")
  for n, c in pr.consts:
    discard pr.constOf(c)
    if c.v.ty.k notin {tyInt, tyFloat, tyBool, tyString, tyWord}:
      pr.err(c.unit, c.t, "A const is a number, a bool or a string")
  for n, f in pr.funcs:
    f.ret = pr.tyNamed(f.unit, f.retT, f.retName)
    for p in f.params.mitems: p.ty = pr.tyNamed(f.unit, p.tyT, p.tyName)
  for n, g in pr.globals:
    if g.st.tyName.len > 0:
      g.ty = pr.tyNamed(g.unit, g.st.tyT, g.st.tyName)
      g.typed = true
    elif g.st.e != nil:
      let (ok, v) = pr.foldConst(g.unit, g.st.e)
      g.ty = if ok: v.ty else: ty(tyInt)
      if g.ty.k == tyWord: g.ty = ty(tyString)
  pr.scanNames()
  var names: HashSet[string]
  for n in pr.funcs.keys: names.incl n
  for n in callsFromPlain(plain, names): pr.funcs[n].calledFromBsl = true
  # Sleeping functions, so a value-returning caller can be told (two passes settle the common cases).
  for n, f in pr.funcs:
    proc sleepsIn(ss: seq[St]): bool =
      for s in ss:
        if s == nil: continue
        if s.k == sSleep: return true
        if s.k in {sIf, sBlock} and (sleepsIn(s.body) or sleepsIn(s.els)): return true
        if s.k == sSwitch:
          for c in s.cases:
            if sleepsIn(c.body): return true
    f.sleeps = sleepsIn(f.body)
  for n, f in pr.funcs: pr.lowerFunc(f)
  # Call depth: 6 per script, counting commands.
  var memo: Table[string, int]
  for n, f in pr.funcs:
    var busy: HashSet[string]
    let d = pr.depthOf(n, memo, busy)
    if d > MaxDepth:
      pr.err(f.unit, f.t, "Its calls nest " & (if d > MaxDepth + 6: "without end" else: $d & " deep") &
             " (commands count): the game stops a script at the 7th; call further with fork",
             error = false)
  # Global variables of each file, then the output files.
  for u in 0 ..< pr.units.len:
    var head = "# Built by Catwalk from " & pr.units[u].path.extractFilename & ": edit that file, " &
               "Build writes this one again.\n\n"
    var globals = ""
    if pr.probeUsed and u == 0: globals.add "var int " & Prefix & "probe = 0;\n"
    for (k, n) in pr.units[u].order:
      if k != topGlobal or n notin pr.globals or pr.globals[n].unit != u: continue
      let g = pr.globals[n]
      var init = CV(ty: g.ty)
      if g.st.e != nil:
        let (ok, v) = pr.foldConst(u, g.st.e)
        if not ok:
          pr.errSpan(u, g.st.e, "A global's first value has to be known at Build (set it in main())")
        elif g.ty.k == tyStruct:
          pr.errSpan(u, g.st.e, "Set a struct in main()")
        elif v.ty.isStr != g.ty.isStr:
          pr.errSpan(u, g.st.e, "This is " & $v.ty & ", not " & $g.ty)
        else:
          init = v
      for (s, t) in pr.flat(g.ty):
        let k = storeK(t)
        var val = defaultText(k)
        if s.len == 0 and g.st.e != nil:
          val = case k
            of tyFloat: fmtFloat(init.cvNum)
            of tyString: "\"" & init.s & "\""
            else:
              if g.ty.k == tyBool: $ord(init.cvNum != 0)
              elif init.ty.k == tyFloat: $int(init.f)
              else: $init.i
        globals.add "var " & paramDecl(k) & " " & n & s & " = " & val & ";\n"
    var chunks: seq[string]
    for (k, n) in pr.units[u].order:
      if k == topFunc and n in pr.funcs and pr.funcs[n].unit == u:
        let f = pr.funcs[n]
        globals.add f.globalsText
        chunks.add f.outText
    var outFiles: seq[(string, string)]
    let base = pr.units[u].path.extractFilename.changeFileExt("")
    var cur = head & globals & (if globals.len > 0: "\n" else: "")
    var parts = 1
    for c in chunks:
      if gameLexemes(cur & c).len > MaxFileTokens and gameLexemes(cur).len > gameLexemes(head).len + 8:
        outFiles.add ((if parts == 1: base & ".bsl" else: base & "_part" & $parts & ".bsl"), cur)
        inc parts
        cur = head
      cur.add c & "\n"
    outFiles.add ((if parts == 1: base & ".bsl" else: base & "_part" & $parts & ".bsl"), cur)
    for (nm, t) in outFiles:
      if gameLexemes(t).len > 8192:
        pr.err(u, -1, nm & " is too big for the game (over 8192 words): split the functions")
    result.units.add BslxOut(path: pr.units[u].path, an: pr.units[u].an, files: outFiles)
  # The level's word table.
  var all: seq[(string, string)]
  for o in result.units:
    for f in o.files: all.add f
  for (p, lines) in plain: all.add (p.extractFilename, lines.join("\n"))
  let bytes = lexemeBytes(all)
  if bytes > LexemeLimit and pr.units.len > 0:
    pr.err(0, -1, "The level's scripts use " & $bytes & " bytes of the game's 32768-byte word table: " &
           "the game crashes as the level loads. Use fewer distinct names and strings")
  elif bytes > LexemeLimit * 9 div 10 and pr.units.len > 0:
    pr.err(0, -1, "The level's scripts use " & $bytes & " of the game's 32768-byte word table " &
           "(it crashes past it)", error = false)
  for o in result.units:
    for d in o.an.diags:
      if d.error: inc result.errors

proc scanBslxDecls*(lines: seq[string]): seq[Decl] =
  ## The functions and global variables a .bslx declares, as plain .bsl sees them (its
  ## consts, enums and structs exist only in .bslx).
  let pr = Prog()
  var u = Unit(lines: lines, an: Analysis(toks: lexBslx(lines)))
  for i, t in u.an.toks:
    if t.kind != tkComment: u.sig.add i
  pr.units.add u
  var ps = Ps(pr: pr, u: 0, fnDecl: -1)
  ps.topLevel()
  for d in pr.an(0).decls:
    if d.isFunc or (d.typ notin ["struct", "enum"] and d.name in pr.globals): result.add d
