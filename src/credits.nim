## Credits of imported models (File > Import > Models, Credits):
## the project keeps each credit by the furniture's class, or for a model
## imported as level geometry by the name its faces carry (Face.model)
## (project.json "credits"), and <project>/Third-party licenses.txt lists
## those whose furniture or faces are in the level. An entry is a block of
## lines after a blank line:
##
##   Model: <class> (<model file>)
##   <the credit, as typed or pasted>
##
## Blocks that don't start with "Model: " are the user's own and stay as they
## are; so does the text of an entry once it's in the file. Build copies the
## file next to the level.

import std/[os, strutils, sets, tables]

const
  LicensesFile* = "Third-party licenses.txt"
  EntryHead = "Model: "

type
  Credit* = object
    text*: string                ## The credit, cleaned (cleanCredit).
    file*: string                ## The model's file name, for the entry's first line.

  LicenseSync* = object
    added*, removed*: seq[string]  ## Classes whose entry was added or removed.
    error*: string               ## The file couldn't be read or written.

proc cleanCredit*(s: string): string =
  ## A credit as one entry: line ends made plain, blank lines (which end an
  ## entry in the file) left out, spaces around the lines trimmed.
  var lines: seq[string]
  for l in s.replace("\r\n", "\n").replace('\r', '\n').split('\n'):
    let t = l.strip
    if t.len > 0: lines.add t
  lines.join("\n")

proc entryClass(firstLine: string): string =
  ## The class an entry is for ("" for the user's own blocks).
  if not firstLine.startsWith(EntryHead): return ""
  let rest = firstLine[EntryHead.len .. ^1].strip
  let sp = rest.find(' ')
  if sp < 0: rest else: rest[0 ..< sp]

proc entryText*(cls: string, c: Credit): string =
  EntryHead & cls & (if c.file.len > 0: " (" & c.file & ")" else: "") & "\n" & c.text

proc splitBlocks(text: string): seq[string] =
  var cur: seq[string]
  for l in text.replace("\r\n", "\n").split('\n'):
    if l.strip.len == 0:
      if cur.len > 0: result.add cur.join("\n")
      cur.setLen 0
    else: cur.add l.strip(leading = false)
  if cur.len > 0: result.add cur.join("\n")

proc syncLicenses*(dir: string, credits: OrderedTable[string, Credit], present: HashSet[string]): LicenseSync =
  ## Makes dir's Third-party licenses.txt list the credits of the classes in
  ## present: entries of classes no longer there go, missing ones are added
  ## (in the credits' order). The file goes when nothing is left in it.
  let path = dir / LicensesFile
  var blocks: seq[string]
  if fileExists(path):
    try: blocks = splitBlocks(readFile(path))
    except IOError as e:
      result.error = e.msg
      return
  var kept: seq[string]
  var listed: HashSet[string]
  for b in blocks:
    let cls = entryClass(b.split('\n')[0])
    if cls.len == 0:
      kept.add b
    elif cls notin present:
      result.removed.add cls
    elif cls notin listed:
      kept.add b
      listed.incl cls
  for cls, c in credits:
    if cls in present and cls notin listed and c.text.len > 0:
      kept.add entryText(cls, c)
      listed.incl cls
      result.added.add cls
  if result.added.len == 0 and result.removed.len == 0: return
  try:
    if kept.len == 0: removeFile(path)
    else: writeFile(path, kept.join("\n\n") & "\n")
  except OSError, IOError:
    result.error = getCurrentExceptionMsg()
