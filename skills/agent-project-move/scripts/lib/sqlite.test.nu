#!/usr/bin/env nu

# ==================================================================================================
# Agent Project Move: SQLite Tests
# ==================================================================================================

use std/assert

use ./sqlite.nu [path-condition sql-quote]

const VALUES = [
  "/work/app"
  "/work/app/sub"
  "/work/apple"
  "/work/axb/sub"
  "/work/a%b"
  "/work/App"
  "/work/café"
  "/"
  "work/app"
]

def rows [table: string, values: list<string>]: nothing -> string {
  $values
  | each {|value| $"INSERT INTO ($table) \(c\) VALUES \((sql-quote $value)\);" }
  | str join " "
}

def "test SQL path conditions select the path and its children" [] {
  let setup = "CREATE TABLE t (id INTEGER PRIMARY KEY, c TEXT); " + (rows "t" $VALUES)
  let cases = [
    {
      name: "exact and children"
      path: "/work/app"
      expected: [1 2]
    }
    {
      name: "a sibling with an underscore"
      path: "/work/a_b"
      expected: []
    }
    {
      name: "a sibling with a percent"
      path: "/work/a"
      expected: []
    }
    {
      name: "a literal percent"
      path: "/work/a%b"
      expected: [5]
    }
    {
      name: "a case difference"
      path: "/work/App"
      expected: [6]
    }
    {
      name: "non-ASCII"
      path: "/work/café"
      expected: [7]
    }
    {
      name: "the root and absolute children"
      path: "/"
      expected: [1 2 3 4 5 6 7 8]
    }
  ]

  for case in $cases {
    let condition = (path-condition "c" [$case.path])
    let run = (
      ^sqlite3 -json ":memory:" $"($setup) SELECT id FROM t WHERE ($condition) ORDER BY id;"
      | complete
    )
    assert equal $run.exit_code 0 $run.stderr
    let output = ($run.stdout | str trim)
    let ids = if $output == "" {
      []
    } else {
      $output
      | from json
      | get id
      | sort
    }

    assert equal $ids $case.expected $case.name
  }
}
