native = [native: 1, native: 2, native: 3, native: 4]

[
  inputs: ["{mix,.formatter}.exs", "{lib,test}/**/*.{ex,exs}"],
  locals_without_parens: native,
  export: [locals_without_parens: native]
]
