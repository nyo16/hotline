locals_without_parens = [
  command: 2,
  on: 2,
  allow: 1,
  step: 1,
  step: 2
]

# Used by "mix format"
[
  inputs: [
    "{mix,.formatter}.exs",
    "{config,lib,test}/**/*.{ex,exs}",
    "examples/*.exs",
    "priv/**/*.exs"
  ],
  locals_without_parens: locals_without_parens,
  # Consumers get the DSL formatting via `import_deps: [:hotline]`.
  export: [locals_without_parens: locals_without_parens]
]
