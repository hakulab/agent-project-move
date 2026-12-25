# ==================================================================================================
# Agent Project Move: Codex
# ==================================================================================================
# Codex state, including rollouts and SQLite databases.
# ==================================================================================================

use ../lib/actions.nu [
  action
  column-actions
  copy-action
  edit-action
  read-utf8
  sql-action
]
use ../lib/bundle.nu [bundle-table]
use ../lib/paths.nu [home-dir path-map valid-path]
use ../lib/rewrite.nu [files-with-path rewrite-text]
use ../lib/selection.nu [select-sessions]
use ../lib/sqlite.nu [
  check-columns
  latest-db
  sql-list
  sqlite-encoding
  sqlite-insert-if-new
  sqlite-literal-rows
  sqlite-reconcile-literals
  sqlite-rows
  table-columns
]

# The projection state goes first, since its AFTER DELETE trigger clears thread_realtime_items.
const PROJECTION_TABLES = ["thread_history_projection_state" "thread_turns" "thread_items"]

const TRANSFER_TABLES = [
  {
    table: "thread_spawn_edges"
    thread_column: "child_thread_id"
    key: "child_thread_id"
  }
  {
    table: "guardian_review_feedback"
    thread_column: "thread_id"
    key: "id"
  }
]

# --------------------------------------------------------------------------------------------------
# Locations
# --------------------------------------------------------------------------------------------------

def root []: nothing -> string {
  $env.CODEX_HOME? | default --empty (home-dir | path join ".codex")
}

# The state database, or null before Codex has created one.
def state-db []: nothing -> any {
  latest-db (root) "state_*.sqlite" ["threads"]
}

# The thread history database, or null before Codex has created one.
def history-db []: nothing -> any {
  latest-db (root) "thread_history_*.sqlite" $PROJECTION_TABLES
}

def plain-rollout-path [path: string]: nothing -> string {
  if ($path | str ends-with ".zst") {
    let end = (($path | str length) - 4)
    $path | str substring 0..<$end
  } else {
    $path
  }
}

def rollout-file [path: string]: nothing -> any {
  if ($path | describe) != "string" { return null }
  let plain = (plain-rollout-path $path)
  if ($plain | path exists) and ($plain | path type) == "file" {
    return {
      file: $plain
      compressed: false
    }
  }

  let compressed = if $plain == $path {
    $"($path).zst"
  } else {
    $path
  }
  if ($compressed | path exists) and ($compressed | path type) == "file" {
    return {
      file: $compressed
      compressed: true
    }
  }
  null
}

def required-rollout [row: record]: nothing -> record {
  let path = ($row | get -o rollout_path)
  if ($path | describe) != "string" {
    error make --unspanned {msg: $"Selected Codex session ($row.id) has no rollout path"}
  }
  let resolved = (rollout-file $path)
  if $resolved == null {
    error make --unspanned {msg: $"Selected Codex session ($row.id) has no rollout file"}
  }
  $resolved
}

# --------------------------------------------------------------------------------------------------
# Scan
# --------------------------------------------------------------------------------------------------

export def scan []: nothing -> list<record> {
  let db = (state-db)
  if $db == null { return [] }

  let sessions = "count(*) AS sessions"
  let last_used = "max(coalesce(updated_at_ms, updated_at * 1000)) AS last_used"
  let query = $"SELECT cwd, ($sessions), ($last_used) FROM threads GROUP BY cwd"
  sqlite-rows $db $query
  | where {|row| valid-path $row.cwd }
  | each {|row|
    {
      assistant: "codex"
      path: $row.cwd
      sessions: ($row.sessions | into int)
      last_used: (
        if $row.last_used == null {
          null
        } else {
          $row.last_used * 1000000 | into datetime
        }
      )
    }
  }
}

# --------------------------------------------------------------------------------------------------
# Session selection
# --------------------------------------------------------------------------------------------------

def selected-threads [
  state: string
  rows: list<record>
  old: string
  --exact
  --session-ids: list<string> = []
]: nothing -> list<record> {
  let edges = if (table-columns $state "thread_spawn_edges" | is-not-empty) {
    sqlite-rows $state "SELECT child_thread_id, parent_thread_id FROM thread_spawn_edges"
  } else {
    []
  }

  let linked = (
    $rows
    | each {|row|
      let edge = (
        $edges
        | where child_thread_id == $row.id
        | first
      )

      let parent = if $edge != null {
        $edge.parent_thread_id
      } else {
        $row
        | get -o attached_thread_parent_id
        | default ($row | get -o parent_thread_id)
      }

      $row | upsert parent $parent
    }
  )

  let ids = (
    select-sessions $linked $old --exact=$exact --session-ids $session_ids
    | get -o id
  )

  $rows | where {|row| $row.id in $ids }
}

# --------------------------------------------------------------------------------------------------
# Move
# --------------------------------------------------------------------------------------------------

def projection-actions [db: any, ids: list<string>]: nothing -> list<record> {
  if ($db == null) or ($ids | is-empty) { return [] }

  let id_list = (sql-list $ids)
  $PROJECTION_TABLES
  | where {|table| table-columns $db $table | is-not-empty }
  | each {|table|
    let statement = $"DELETE FROM ($table) WHERE thread_id IN \(($id_list)\)"
    sql-action "codex" "thread-history" $db [$statement] $"reset ($table)" --derived
  }
}

export def plan-move [
  old: string
  new: string
  --exact
  --session-ids: list<string> = []
]: nothing -> list<record> {
  let state = (state-db)
  if $state == null { return [] }

  let home = (root)
  let rewrite = {|content| rewrite-text $content $old $new }
  let inventory = (sqlite-rows $state "SELECT * FROM threads")
  let selective = $exact or ($session_ids | is-not-empty)
  let threads = if $selective {
    selected-threads $state $inventory $old --exact=$exact --session-ids $session_ids
  } else {
    $inventory
  }
  if $selective and ($threads | is-empty) { return [] }
  let rollouts = if $selective {
    $threads
    | each {|row| required-rollout $row | get file }
    | uniq
    | files-with-path $old $in
  } else {
    files-with-path $old [
      ($home | path join "sessions")
      ($home | path join "archived_sessions")
    ]
  }
  let predicate = if $selective { $"id IN \((sql-list ($threads | get id))\)" } else { null }
  let edited_ids = (
    $threads
    | where {|row|
      let path = ($row | get -o rollout_path)
      (
        (($path | describe) == "string")
        and ($rollouts | any {|file| (plain-rollout-path $file) == (plain-rollout-path $path)})
      )
    }
    | get id
  )

  let actions = (
    column-actions "codex" [
      {
        db: $state
        table: "threads"
        column: "cwd"
        where: $predicate
      }
      {
        db: $state
        table: "threads"
        column: "sandbox_policy"
        json: true
        where: $predicate
      }
    ] $old $new
  )

  let rollout_actions = (
    $rollouts
    | each {|file| edit-action "codex" "rollouts" $file $rewrite "rewrite cwd" }
  )

  $actions ++ $rollout_actions ++ (projection-actions (history-db) $edited_ids)
}

# --------------------------------------------------------------------------------------------------
# Retirement
# --------------------------------------------------------------------------------------------------

def delete-threads [state: string, threads: list<record>]: nothing -> list<record> {
  let ids = ($threads | get -o id)
  mut actions = []

  for row in $threads {
    let rollout = ($row | get -o rollout_path)
    if ($rollout | describe) == "string" {
      let resolved = (rollout-file $rollout)
      if $resolved != null {
        $actions ++= [(action "codex" "rollouts" "delete" $resolved.file "rollout")]
      }
    }
  }

  if ($ids | is-not-empty) {
    let id_list = (sql-list $ids)
    let delete = $"DELETE FROM threads WHERE id IN \(($id_list)\)"
    let edges = if (table-columns $state "thread_spawn_edges" | is-not-empty) {
      let edge_where = $"child_thread_id IN \(($id_list)\) OR parent_thread_id IN \(($id_list)\)"
      [$"DELETE FROM thread_spawn_edges WHERE ($edge_where)"]
    } else {
      []
    }

    let statements = ($edges ++ [$delete])
    let remove = (
      sql-action "codex" "threads" $state $statements "delete threads" --rows-first --foreign-keys
    )
    $actions ++= [$remove]

    $actions ++= (projection-actions (history-db) $ids)
  }

  $actions
}

export def plan-retire [
  old: string
  --exact
  --session-ids: list<string> = []
]: nothing -> list<record> {
  let state = (state-db)
  if $state == null { return [] }
  let inventory = (sqlite-rows $state "SELECT * FROM threads")
  let threads = (selected-threads $state $inventory $old --exact=$exact --session-ids $session_ids)
  mut actions = (delete-threads $state $threads)
  let projects = (
    $threads
    | get -o project_id
    | compact
    | uniq
  )

  if ($projects | is-not-empty) {
    let unused = "NOT EXISTS (SELECT 1 FROM threads WHERE threads.project_id = projects.id)"
    let statement = $"DELETE FROM projects WHERE id IN \((sql-list $projects)\) AND ($unused)"
    let description = "remove unreferenced projects"
    $actions ++= [
      (sql-action "codex" "projects" $state [$statement] $description --rows-first --foreign-keys)
    ]
  }
  $actions
}

# --------------------------------------------------------------------------------------------------
# Transfer
# --------------------------------------------------------------------------------------------------

export def export-bundle [
  old: string
  --exact
  --session-ids: list<string> = []
]: nothing -> record {
  let db = (state-db)
  if $db == null {
    return {
      assistant: "codex"
      old: $old
      files: []
      tables: []
    }
  }

  let inventory = (sqlite-rows $db "SELECT * FROM threads")
  let threads = (selected-threads $db $inventory $old --exact=$exact --session-ids $session_ids)

  let files = (
    $threads
    | each {|row|
      let resolved = (required-rollout $row)
      let name = ($resolved.file | path relative-to (root))
      {
        kind: "rollouts"
        project: $row.cwd
        name: $name
        source: $resolved.file
        thread: $row.id
        compress: $resolved.compressed
      }
    }
  )

  let project_ids = (
    $threads
    | get -o project_id
    | compact
    | uniq
  )

  let projects = if ($project_ids | is-not-empty) {
    sqlite-rows $db "SELECT * FROM projects"
    | where {|row| $row.id in $project_ids }
  } else {
    []
  }

  mut tables = [
    {
      db: "state"
      table: "projects"
      columns: (table-columns $db "projects")
      rows: $projects
      key: ["id"]
    }
    {
      db: "state"
      table: "threads"
      columns: (table-columns $db "threads")
      rows: $threads
      key: ["id"]
    }
  ]

  let root_columns = (table-columns $db "project_roots")
  if ($root_columns | is-not-empty) {
    let roots = (
      sqlite-rows $db "SELECT * FROM project_roots"
      | where {|row| $row.project_id in $project_ids }
    )

    $tables ++= [
      {
        db: "state"
        table: "project_roots"
        columns: $root_columns
        rows: $roots
        key: ["project_id" "position"]
      }
    ]
  }

  let ids = (sql-list ($threads | get -o id))
  for spec in $TRANSFER_TABLES {
    let columns = (table-columns $db $spec.table)
    if ($columns | is-not-empty) {
      let condition = $"($spec.thread_column) IN \(($ids)\)"
      $tables ++= [
        {
          db: "state"
          table: $spec.table
          columns: $columns
          rows: (sqlite-literal-rows $db $spec.table $columns $condition)
          key: [$spec.key]
          encoding: "sql-literals"
        }
      ]
    }
  }

  {
    assistant: "codex"
    old: $old
    files: $files
    tables: $tables
    state_encoding: (sqlite-encoding $db)
  }
}

def rollout-target [file: record]: nothing -> string {
  let name = ($file.name | into string)
  if ($file | get -o compress | default false) and not ($name | str ends-with ".zst") {
    $"($name).zst"
  } else {
    $name
  }
}

def rollout-content [path: string, compressed: bool]: nothing -> string {
  read-utf8 $path --compressed=$compressed
}

def dependent-statements [
  db: string
  tables: list<record>
  encoding: string
]: nothing -> list<string> {
  if ($tables | any {|spec| ($spec.entry | get -o encoding) == "sql-literals" }) {
    let local = (sqlite-encoding $db)
    if $encoding != $local {
      error make --unspanned {
        msg: $"Codex bundle uses SQLite text encoding ($encoding), but this host uses ($local)"
      }
    }
  }

  $tables
  | each {|spec|
    let table = $spec.entry
    check-columns $db $spec.table $table.columns "Codex"
    let encoding = ($table | get -o encoding)
    let legacy = $encoding == null and $spec.table == "thread_spawn_edges"
    if not $legacy and $encoding != "sql-literals" {
      error make --unspanned {msg: $"Invalid SQLite encoding for ($spec.table) in the bundle"}
    }
    sqlite-reconcile-literals $db $spec.table $table.columns $spec.key $table.rows --legacy=$legacy
  }
  | flatten
}

export def plan-import [bundle: record, --target: string]: nothing -> list<record> {
  let rewrite = if $target == null {
    null
  } else {
    {|content| rewrite-text $content $bundle.old $target }
  }

  let state_db = (state-db)
  let projects = (bundle-table $bundle "projects")
  let roots = (bundle-table $bundle "project_roots")
  let threads = (bundle-table $bundle "threads")
  let dependents = (
    $TRANSFER_TABLES
    | each {|spec| $spec | insert entry (bundle-table $bundle $spec.table) }
    | where {|spec| $spec.entry.rows | is-not-empty }
  )
  let has_rows = (
    [$projects.rows $roots.rows $threads.rows $dependents]
    | any {|rows| $rows | is-not-empty }
  )
  if $state_db == null and $has_rows {
    error make --unspanned {
      msg: "Codex import found no state database"
      help: "Start Codex once on this host, then rerun the import."
    }
  }
  if ($projects.rows | is-not-empty) {
    check-columns $state_db "projects" $projects.columns "Codex"
  }
  if ($threads.rows | is-not-empty) {
    check-columns $state_db "threads" $threads.columns "Codex"
  }
  if ($roots.rows | is-not-empty) {
    check-columns $state_db "project_roots" $roots.columns "Codex"
  }

  let local_threads = if $state_db == null {
    []
  } else {
    sqlite-rows $state_db "SELECT * FROM threads"
  }

  let imported = ($local_threads | get -o id)
  for file in $bundle.files {
    if ($file | get -o thread | default "") not-in $imported { continue }
    let row = (
      $local_threads
      | where id == $file.thread
      | first
    )
    let local = (rollout-file $row.rollout_path)
    if $local == null {
      error make --unspanned {msg: $"Existing thread ($file.thread) has no readable rollout"}
    }
    let content = (rollout-content $file.bundle ($file | get -o compress | default false))
    let source_body = if $rewrite == null {
      $content
    } else {
      do $rewrite $content
    }

    let local_body = (rollout-content $local.file $local.compressed)
    if $source_body != $local_body {
      error make --unspanned {msg: $"Existing thread ($file.thread) differs from the bundle"}
    }
  }

  mut actions = []

  for file in $bundle.files {
    if ($file | get -o thread | default "") in $imported { continue }
    let source = $file.bundle
    let to = (root | path join (rollout-target $file))
    let compress = ($file | get -o compress | default false)
    if ($to | path exists) {
      let content = (rollout-content $source $compress)
      let expected = if $rewrite == null {
        $content
      } else {
        do $rewrite $content
      }

      let equal = $expected == (rollout-content $to $compress)
      if $equal { continue }
      let help = (
        "Compare the two files. Delete or rename the local file if the bundle's copy should win,"
        + " then rerun the import."
      )
      error make --unspanned {
        msg: $"($to) already exists with content that differs from the bundle's copy"
        help: $help
      }
    }
    let label = "import rollout"
    let write = (
      copy-action "codex" "rollouts" $source $to $label --transform $rewrite --compressed=$compress
    )
    $actions ++= [$write]
  }

  let local_ids = if $state_db == null or ($projects.rows | is-empty) {
    []
  } else {
    sqlite-rows $state_db "SELECT id FROM projects"
    | get -o id
  }

  let project_statements = (
    $projects.rows
    | where {|row| $row.id not-in $local_ids }
    | each {|row| sqlite-insert-if-new "projects" $projects.columns $row }
  )

  let mapped_roots = (
    $roots.rows
    | each {|row|
      if $target == null {
        $row
      } else {
        $row | upsert path (path-map $bundle.old $target $row.path)
      }
    }
  )

  if $target != null and ($roots.columns | is-not-empty) and ($local_ids | is-not-empty) {
    check-columns $state_db "project_roots" $roots.columns "Codex"
    let local_roots = (sqlite-rows $state_db "SELECT * FROM project_roots")
    for project in ($projects.rows | where {|row| $row.id in $local_ids }) {
      let expected = (
        $mapped_roots
        | where project_id == $project.id
        | sort-by position
        | get -o path
      )

      let actual = (
        $local_roots
        | where project_id == $project.id
        | sort-by position
        | get -o path
      )

      if $actual != $expected {
        error make --unspanned {
          msg: $"Existing project ($project.id) has different roots from the targeted import"
        }
      }
    }
  }

  let root_statements = (
    $mapped_roots
    | where {|row| $row.project_id not-in $local_ids }
    | each {|row| sqlite-insert-if-new "project_roots" $roots.columns $row }
  )

  let mapped = (
    $threads.rows
    | where {|row| $row.id not-in $imported }
    | each {|row|
      let row = if $rewrite == null {
        $row
      } else {
        let mapped = ($row | upsert cwd (path-map $bundle.old $target $row.cwd))
        if ($row has "sandbox_policy") and $row.sandbox_policy != null {
          $mapped | upsert sandbox_policy (rewrite-text $row.sandbox_policy $bundle.old $target)
        } else {
          $mapped
        }
      }

      let file = (
        $bundle.files
        | where thread == $row.id
        | get -o 0
      )
      if $file != null {
        let name = (plain-rollout-path (rollout-target $file))
        $row | upsert rollout_path (root | path join $name)
      } else {
        $row
      }
    }
  )

  let thread_statements = (
    $mapped
    | each {|row| sqlite-insert-if-new "threads" $threads.columns $row }
  )

  let dependent_statements = if ($dependents | is-empty) {
    []
  } else {
    let encoding = ($bundle | get -o state_encoding | default "unspecified")
    dependent-statements $state_db $dependents $encoding
  }
  let statements = (
    $project_statements ++ $root_statements ++ $thread_statements ++ $dependent_statements
  )
  if ($statements | is-not-empty) {
    let load = (sql-action "codex" "state" $state_db $statements "import state")
    $actions ++= [$load]
  }

  $actions
}
