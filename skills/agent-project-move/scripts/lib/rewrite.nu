# ==================================================================================================
# Agent Project Move: Rewrites
# ==================================================================================================
# JSON string tokens that hold a recorded path and file selection.
# ==================================================================================================

# Codex records some path fields as file URIs. Mirrors the url crate's Unix `from_file_path` set
# (`SPECIAL_PATH_SEGMENT`) behind Codex's PathUri, which keeps `-`, `_`, `~`, and the
# sub-delimiters literal and escapes `\`.
export def file-uri [path: string]: nothing -> string {
  let encoded = (
    $path
    | split chars
    | each {|ch|
      if ($ch =~ '^[A-Za-z0-9/!$&''()*+,.:;=@\[\]^_~|-]$') {
        $ch
      } else {
        $ch | url encode --all
      }
    }
    | str join
  )
  $"file://($encoded)"
}

export def json-escape [text: string]: nothing -> string {
  $text
  | to json
  | str substring 1..<(-1)
}

# A JSON string token equal to a path or under it, plain or as a file URI.
def path-pattern [old: string]: nothing -> string {
  let plain = (json-escape $old | str escape-regex)
  let uri = (json-escape (file-uri $old) | str escape-regex)
  let boundary = if $old == "/" { "" } else { '(?=["/])' }
  '(?<!\\)"(' + $plain + '|' + $uri + ')' + $boundary
}

# The lines ripgrep matched. Exit status 1 means no match.
export def rg-lines [args: list<string>]: nothing -> list<string> {
  let run = (^rg ...$args | complete)
  if $run.exit_code > 1 {
    error make --unspanned {
      msg: $"rg failed: ($run.stderr | str trim)"
      help: "Check that ripgrep can read the searched directories."
    }
  }
  if ($run.stdout | describe) != "string" { return [] }
  $run.stdout
  | lines
  | compact --empty
}

# The path a matched `"key":"<value>"` token holds, decoded from its JSON escapes.
export def json-value [value: string]: nothing -> string {
  $"\"($value)\"" | from json
}

# The files holding a string token for the path, compressed ones included.
export def files-with-path [
  old: string
  roots: list<string>
  --glob (-g): list<string> = []
]: nothing -> list<string> {
  let existing = ($roots | where {|root| $root | path exists })
  if ($existing | is-empty) { return [] }

  let globs = (
    $glob
    | each {|pattern| ["-g" $pattern] }
    | flatten
  )
  let flags = [
    "-a"
    "-z"
    "-P"
    "-l"
    "--hidden"
    "--no-ignore"
    ...$globs
    "-e"
    (path-pattern $old)
    "--"
    ...$existing
  ]
  rg-lines $flags
  | sort
}

def rewrite-token [content: string, old: string, new: string, root: bool]: nothing -> string {
  # Lookbehinds over a multi-megabyte transcript line exceed the regex engine's backtrack limit,
  # so the preceding character and the delimiter are captured.
  let boundary = if $root { '("?)' } else { '(["/])' }
  let pattern = '(^|[^\\])"(' + ($old | str escape-regex) + ')' + $boundary
  $content | str replace --all --regex $pattern {|before, matched, delimiter|
    let suffix = if $delimiter == '"' {
      '"'
    } else if ($new | str ends-with "/") {
      ""
    } else {
      "/"
    }
    $"($before)\"($new)($suffix)"
  }
}

export def rewrite-text [content: string, old: string, new: string]: nothing -> string {
  let root = $old == "/"
  let plain = (rewrite-token $content (json-escape $old) (json-escape $new) $root)
  rewrite-token $plain (json-escape (file-uri $old)) (json-escape (file-uri $new)) $root
}
