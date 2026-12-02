-- The test helpers themselves, because one line in them silently broke 40 tests.
--
-- On 2026-12-02 a full round came back "227 passed, 40 failed" and every one of the 40 was the same error:
-- `sandbox/tests/helpers.lua:35: bad argument #4 to 'format' (not a number in proper range)`. Each of those files
-- passed completely when run on its own (test_computer 10/10, test_fileserver 17/17), so nothing was wrong with the
-- tests -- the round itself had broken the helper.
--
-- H.tmpdir() named its directory with `%d` and `os.clock() * 1000000`. This interpreter's %d refuses anything above
-- 2^31-1 (measured here: 2147483647 formats, 2147483648 is refused), and that product crosses the limit at
-- os.clock() = 2147 seconds, which is 35.8 MINUTES. The full round takes longer than that, so every test that made a
-- temp directory in the last stretch of the round threw -- and the round could never come back clean, no matter what
-- the fleet code did. That is the worst kind of broken check: it fails loudly enough to be dismissed as noise.
--
-- These tests stub os.clock, which is the only way to reach the condition without waiting 36 minutes.
return {
  ["a temp directory can still be named after the round has run for over 36 minutes"] =
  function(H)
    local saved = os.clock
    os.clock = function() return 2500 end        -- 2500 s * 1e6 = 2.5e9, past this interpreter's %d limit
    local ok, dir = pcall(H.tmpdir)
    os.clock = saved
    H.ok(ok, "this threw 'not a number in proper range' and took 40 tests with it: " .. tostring(dir))
    H.ok(type(dir) == "string" and #dir > 0, "and it still returns a path")
  end,

  ["the name is still unique for two calls in the same second"] =
  function(H)
    -- The clock part exists to separate two directories made in the same second; the fix must not flatten it.
    local saved = os.clock
    os.clock = function() return 2500 end
    local a = H.tmpdir()
    local b = H.tmpdir()
    os.clock = saved
    H.ok(a ~= b, "two tmpdirs in the same second must not collide: " .. tostring(a))
  end,

  ["a normal short-run clock still works"] =
  function(H)
    local saved = os.clock
    os.clock = function() return 0.5 end
    local ok, dir = pcall(H.tmpdir)
    os.clock = saved
    H.ok(ok and type(dir) == "string", "the ordinary case must not regress: " .. tostring(dir))
  end,
}
