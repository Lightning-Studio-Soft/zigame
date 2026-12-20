-- tests/play.lua -- the empty template's play test (docs/TESTING.md).
--
-- There is nothing to play yet, so this asserts the only two things that
-- matter at this point: the scene loads, and a hundred frames of it change
-- nothing and break nothing. Add your own `test(...)` blocks below as you add
-- entities — `zigame test .` runs every file in this folder.

test("the scene loads and steps quietly", function(t)
  t.load("scenes/main.json")
  t.expect(t.entity("Camera") ~= nil, "there is a camera to look through")
  t.expect(t.entity("Sun") ~= nil, "and a light to see by")

  local before = t.digest()
  t.step(100)
  t.expect(t.frame() == 100, "a hundred frames were stepped, got " .. t.frame())
  t.expect(t.digest() == before, "an empty scene does not change on its own")

  local errors = t.events({ kind = "script_error" })
  t.expect(#errors == 0, "no script errors, got " .. #errors)
end)
