defmodule Hemoplague.Test.Terms do
  use Hemoplague,
    source: "test/native/terms",
    namespace: "terms",
    structs: %{"terms.Person" => Hemoplague.Test.Person}
end
