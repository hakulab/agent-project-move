# ==================================================================================================
# Agent Project Move: OMP
# ==================================================================================================
# OMP session transcripts and their owned artifacts.
# ==================================================================================================

use ../lib/actions.nu [
  action
  copy-action
  edit-action
  merge-actions
  read-utf8
  same-content
  session-merge-actions
  session-move-targets
]
use ../lib/paths.nu [
  files-under
  home-dir
  jsonl-stem
  outermost-paths
  path-map
  path-match
  valid-path
]
use ../lib/rewrite.nu [files-with-path rewrite-text]
use ../lib/selection.nu [scan-sessions select-sessions]
use ./omp-blobs.nu

# --------------------------------------------------------------------------------------------------
# Locations
# --------------------------------------------------------------------------------------------------

def agent-dir []: nothing -> string {
  $env.PI_CODING_AGENT_DIR? | default --empty (home-dir | path join ".omp/agent")
}

def session-root []: nothing -> string { agent-dir | path join "sessions" }

def archive-root []: nothing -> string { agent-dir | path join "archive/sessions" }

def blob-root []: nothing -> string { agent-dir | path join "blobs" }

# Resolve a path without requiring it to exist.
def resolved-path [path: string]: nothing -> string {
  ^realpath -m $path | str trim
}

# --------------------------------------------------------------------------------------------------
# Encodings
# --------------------------------------------------------------------------------------------------

# Mirrors OMP: session directories resolve the cwd, home, and temp dir through realpath.
def session-encode [path: string, home: string, tmp: string]: nothing -> string {
  let real = (resolved-path $path)
  let home = (resolved-path $home)
  let tmp = (resolved-path $tmp)

  if $real == $home or (path-match $home $real) {
    let relative = if $real == $home {
      ""
    } else {
      $real | str substring (($home | str length) + 1)..
    }
    "-" + ($relative | str replace --all --regex '[/\\:]' "-")
  } else if $real == $tmp or (path-match $tmp $real) {
    let relative = if $real == $tmp {
      ""
    } else {
      $real | str substring (($tmp | str length) + 1)..
    }
    "-tmp-" + ($relative | str replace --all --regex '[/\\:]' "-")
  } else {
    let stripped = ($real | str replace --regex "^/" "")
    $"--($stripped | str replace --all --regex '[/\\:]' '-')--"
  }
}

export def session-encode-here [path: string]: nothing -> string {
  let tmp = ($env.TMPDIR? | default --empty "/tmp")
  session-encode $path (home-dir) $tmp
}

# --------------------------------------------------------------------------------------------------
# Scan
# --------------------------------------------------------------------------------------------------

def session-header [file: string]: nothing -> any {
  if not ($file | str ends-with ".jsonl") { return null }
  open --raw $file
  | lines
  | each {|line|
    try {
      let row = ($line | from json)
      if ($row | describe | str starts-with "record") { $row } else { null }
    } catch {
      null
    }
  }
  | where {|row| ($row | get -o type) == "session" }
  | first
}

def session-records []: nothing -> list<record> {
  mut rows = []
  for spec in [
    {
      kind: "sessions"
      root: (session-root)
    }
    {
      kind: "archives"
      root: (archive-root)
    }
  ] {
    for file in (files-under $spec.root | where {|file| $file | str ends-with ".jsonl" }) {
      let header = (session-header $file)
      if $header == null { continue }
      let project = (
        $file
        | path relative-to $spec.root
        | split row "/"
        | first
      )
      let directory = ($spec.root | path join $project)
      $rows ++= [
        {
          id: $header.id
          cwd: $header.cwd
          parent: ($header | get -o parentSession)
          file: $file
          directory: $directory
          kind: $spec.kind
        }
      ]
    }
  }

  let inventory = $rows
  $inventory
  | each {|row|
    let file = $row.file
    let parent = ($row | get -o parent)
    let explicit = if $parent != null {
      $inventory
      | where {|candidate| $candidate.id == $parent or $candidate.file == $parent }
      | sort-by {|candidate| $candidate.file | str length }
      | last
    } else {
      null
    }
    let linked = if $explicit != null {
      $explicit
    } else if $parent == null {
      $inventory
      | where {|candidate|
        (
          $candidate.file != $file
          and (path-match ($candidate.file | jsonl-stem) $file)
        )
      }
      | sort-by {|candidate| $candidate.file | str length }
      | last
    } else {
      null
    }

    let main = (
      $inventory
      | where {|candidate|
        (
          $candidate.directory == $row.directory
          and ($candidate.file | path dirname) == $row.directory
        )
      }
      | first
    )
    let owner = ($main.cwd? | default $row.cwd)
    $row
    | upsert parent $linked.id?
    | upsert owner $owner
  }
}

export def scan []: nothing -> list<record> {
  session-records | scan-sessions "omp"
}

# --------------------------------------------------------------------------------------------------
# Move
# --------------------------------------------------------------------------------------------------

def remap-parent [content: string, new: string]: nothing -> string {
  $content
  | split row "\n"
  | each {|line|
    let header = try {
      $line | from json
    } catch {
      null
    }

    if ($header | get -o type) != "session" {
      return $line
    }
    let field = (
      $line
      | parse --regex '(?<prefix>"parentSession"\s*:\s*)(?<value>"(?:\\.|[^"\\])*")'
      | first
    )
    if $field == null { return $line }
    let original = ($field.prefix + $field.value)
    let mapped = ($field.prefix + ($new | to json --raw))
    $line | str replace $original $mapped
  }
  | str join "\n"
}

def parent-target [file: string, targets: list<record>]: nothing -> any {
  let original = (session-header $file | get -o parentSession)
  let mapped = (
    $targets
    | where source_path == $original
    | first
    | get -o target
  )
  if $mapped != null {
    $mapped
  } else if (valid-path $original) {
    $original
  } else {
    null
  }
}

def journal-edit-action [
  kind: string
  file: string
  targets: list<record>
  old: string
  new: string
]: nothing -> any {
  let content = (read-utf8 $file)
  let parent = (parent-target $file $targets)
  let rewrite = {|text|
    let rewritten = (rewrite-text $text $old $new)
    if $parent == null { $rewritten } else { remap-parent $rewritten $parent }
  }
  if (do $rewrite $content) != $content {
    edit-action "omp" $kind $file $rewrite "rewrite session paths"
  }
}

def session-actions [
  records: list<record>
  candidates: list<string>
  old: string
  new: string
]: nothing -> list<record> {
  mut targets = []
  mut merges = []

  for path in $candidates {
    let mapped = (path-map $old $new $path)
    for spec in [
      {
        kind: "sessions"
        root: (session-root)
        from: $path
        to: $mapped
      }
      {
        kind: "archives"
        root: (archive-root)
        from: $path
        to: $mapped
      }
    ] {
      let source = ($spec.root | path join (session-encode-here $spec.from))
      let target = ($spec.root | path join (session-encode-here $spec.to))
      $merges = (
        $merges
        ++ (merge-actions "omp" $spec.kind $source $target $"merge ($spec.kind) directory")
      )
      if $source == $target { continue }
      $targets = (
        $targets
        ++ (
          $records
          | where {|row| path-match $source $row.file }
          | each {|row|
            {
              source_path: $row.file
              target: (path-map $source $target $row.file)
            }
          }
        )
      )
    }
  }

  let targets = $targets
  let parent_files = (
    $records
    | where {|row|
      let original = (session-header $row.file | get -o parentSession)
      $targets | any {|entry| $entry.source_path == $original }
    }
    | get -o file
  )
  let archive_prefix = (archive-root)
  let session_files = (files-with-path $old [(session-root) (archive-root)])
  let edits = (
    $session_files ++ $parent_files
    | uniq
    | each {|file|
      let kind = if (path-match $archive_prefix $file) { "archives" } else { "sessions" }
      journal-edit-action $kind $file $targets $old $new
    }
    | compact
  )
  $edits ++ $merges
}

export def plan-move [
  old: string
  new: string
  --exact
  --session-ids: list<string> = []
]: nothing -> list<record> {
  let records = (session-records)
  if $exact or ($session_ids | is-not-empty) {
    let selected = (select-sessions $records $old --exact=$exact --session-ids $session_ids)
    let targets = (session-move-targets $selected $old $new {|path| session-encode-here $path })
    let edits = (
      $targets
      | each {|row| journal-edit-action $row.store $row.source_path $targets $old $new }
      | compact
    )
    return ($edits ++ (session-merge-actions "omp" "sessions" $targets))
  }
  let recorded = (
    ($records | get -o cwd) ++ ($records | get -o owner)
    | where {|path| (valid-path $path) and (path-match $old $path) }
  )
  let candidates = ($recorded ++ [$old] | uniq)
  session-actions $records $candidates $old $new
}

# --------------------------------------------------------------------------------------------------
# Retirement
# --------------------------------------------------------------------------------------------------

export def plan-retire [
  old: string
  --exact
  --session-ids: list<string> = []
]: nothing -> list<record> {
  let records = (session-records)
  let selected = (select-sessions $records $old --exact=$exact --session-ids $session_ids)
  let session_files = (
    $selected
    | get file
    | uniq
  )

  let subtrees = (
    $session_files
    | each {|file| $file | jsonl-stem }
    | where {|path| $path | path exists }
  )

  $session_files ++ $subtrees
  | outermost-paths $in
  | each {|file| action "omp" "sessions" "delete" $file "retire session tree" }
}

# --------------------------------------------------------------------------------------------------
# Transfer
# --------------------------------------------------------------------------------------------------

export def export-bundle [
  old: string
  --exact
  --session-ids: list<string> = []
]: nothing -> record {
  let records = (session-records)
  let selected = (select-sessions $records $old --exact=$exact --session-ids $session_ids)
  mut files = []
  for row in $selected {
    let subtree = ($row.file | jsonl-stem)
    for file in ([$row.file] ++ (files-under $subtree)) {
      let header = (session-header $file)
      $files ++= [
        {
          kind: $row.kind
          project: $row.owner
          name: ($file | path relative-to $row.directory)
          source: $file
          source_path: (if $header == null { null } else { $file })
          session: ($header | get -o id)
        }
      ]
    }
  }
  let journals = (
    $files
    | get source
    | where {|file| $file | str ends-with ".jsonl" }
    | uniq
  )
  let pool = (blob-root)
  $files = (($files | uniq) ++ (omp-blobs export-files $journals $pool))

  {
    assistant: "omp"
    old: $old
    blob_root: $pool
    files: $files
    tables: []
  }
}

def artifact-target [file: record, targets: list<record>]: nothing -> string {
  if $file.existing { return $file.target }
  let owner = (
    $targets
    | where {|candidate|
      let stem = ($candidate.name | jsonl-stem)
      (
        $candidate.header != null and $candidate.kind == $file.kind
        and $candidate.project == $file.project
        and ($file.name | str starts-with ($stem + "/"))
      )
    }
    | sort-by {|candidate| $candidate.name | str length } --reverse
    | first
  )

  if $owner == null { return $file.target }
  let source = ($owner.name | jsonl-stem)
  let target = (artifact-target $owner $targets | jsonl-stem)
  path-map $source $target $file.name
}

def mapped-parent [file: record, targets: list<record>, --remap]: nothing -> any {
  let parent = ($file.header | get -o parentSession)
  if not (valid-path $parent) { return null }
  let target = (
    $targets
    | where {|entry| $entry.source_path == $parent }
    | first
  )

  if $target == null or (not $remap and $target.target == $parent) {
    null
  } else {
    $target.target
  }
}

export def plan-import [bundle: record, --target: string]: nothing -> list<record> {
  let blob_roots = (omp-blobs import-roots $bundle)
  let destination = $target
  let rewritten = if $destination == null {
    []
  } else {
    let sources = (
      $bundle.files
      | where {|file| $file.kind in ["sessions" "archives"] }
      | get -o bundle
    )
    files-with-path $bundle.old $sources
  }

  let journals = (
    $bundle.files
    | where {|file|
      (
        $file.kind in ["sessions" "archives"]
        and ($file.name | str ends-with ".jsonl")
      )
    }
    | get -o bundle
  )
  let blob_sources = (
    $blob_roots
    | each {|root| files-with-path $root $journals }
    | flatten
    | uniq
  )
  let local_inventory = (session-records)

  let planned = (
    $bundle.files
    | each {|file|
      let header = if $file.kind in ["sessions" "archives"] {
        session-header $file.bundle
      } else {
        null
      }

      let local = if $header == null {
        null
      } else {
        $local_inventory
        | where {|row|
          $row.id == $header.id
        }
        | first
      }

      let target = if $local != null {
        $local.file
      } else {
        let project = if $destination == null {
          $file.project
        } else {
          path-map $bundle.old $destination $file.project
        }

        match $file.kind {
          "sessions" => (session-root | path join (session-encode-here $project) $file.name)
          "archives" => (archive-root | path join (session-encode-here $project) $file.name)
          "blobs" => (blob-root | path join $file.name)
          _ => {
            error make --unspanned {msg: $"Unknown OMP file kind ($file.kind)"}
          }
        }
      }

      $file | merge {
        header: $header
        existing: ($local != null)
        target: $target
      }
    }
  )

  let targets = ($planned | each {|file| $file | upsert target (artifact-target $file $planned) })

  mut actions = []

  for file in $targets {
    let parent = (mapped-parent $file $targets --remap=($destination != null))
    let content = if (
      $file.header != null or $file.bundle in $rewritten or $file.bundle in $blob_sources
    ) {
      open --raw $file.bundle
    } else {
      null
    }

    let rewrite = $file.bundle in $rewritten and ($content | describe) == "string"
    let blob_rewrite = $file.bundle in $blob_sources and ($content | describe) == "string"
    let transform = if not $rewrite and not $blob_rewrite and $parent == null {
      null

    } else {
      {|content|
        let content = if $rewrite {
          rewrite-text $content $bundle.old $destination
        } else {
          $content
        }

        let content = if $blob_rewrite {
          $blob_roots | reduce --fold $content {|root, text|
            let source = if $rewrite {
              path-map $bundle.old $destination $root
            } else {
              $root
            }
            rewrite-text $text $source (blob-root)
          }
        } else {
          $content
        }

        if $parent == null {
          $content
        } else {
          remap-parent $content $parent
        }
      }

    }

    let expected = if $file.header != null or $transform != null {
      if $transform == null {
        $content
      } else {
        do $transform $content
      }
    } else {
      null
    }

    if $file.header != null {
      let copies = (
        $local_inventory
        | where {|row| $row.id == $file.header.id }
      )

      for copy in $copies {
        if (open --raw $copy.file) != $expected {
          error make --unspanned {
            msg: $"Existing session ($file.header.id) differs from the bundle"
          }
        }
      }
    }

    if ($file.target | path exists) {
      let equal = if $expected == null {
        same-content $file.bundle $file.target
      } else {
        (open --raw $file.target) == $expected
      }
      if $equal { continue }
      error make --unspanned {
        msg: $"($file.target) already exists with content that differs from the bundle's copy"
        help: "Compare the two files, then reconcile the copies before importing again."
      }
    }

    let copy = (
      copy-action "omp" "files" $file.bundle $file.target "import file" --transform $transform
    )

    $actions ++= [$copy]
  }

  $actions
}
