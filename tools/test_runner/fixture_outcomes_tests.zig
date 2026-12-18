//! The fixture's second file (`fixture_tests.zig` names all three): tests
//! that pass, skip and fail, for the runner's counts.

test "fixture five" {}
test "fixture six" {}
test "fixture seven" {}

test "fixture skips" {
    return error.SkipZigTest;
}

test "fixture fails" {
    return error.FixtureFailed;
}
