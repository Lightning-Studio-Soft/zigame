//! `stream.parseLine` against lines captured from Claude Code 2.1.258 on
//! 2026-09-02 through `zig build agent-probe`. Paths,
//! plugin lists and usage blocks are trimmed; every shape is verbatim.
const std = @import("std");
const api = @import("api.zig");
const stream = @import("stream.zig");

const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;

const Parsed = struct {
    list: std.ArrayList(api.Event),

    fn deinit(self: *Parsed) void {
        for (self.list.items) |event| stream.freeEvent(testing.allocator, event);
        self.list.deinit(testing.allocator);
    }

    fn items(self: *const Parsed) []const api.Event {
        return self.list.items;
    }
};

fn parse(line: []const u8) !Parsed {
    var parsed: Parsed = .{ .list = .empty };
    errdefer parsed.deinit();
    try stream.parseLine(testing.allocator, line, &parsed.list);
    return parsed;
}

const init_line =
    \\{"type":"system","subtype":"init","cwd":"D:\\Dev\\proj","session_id":"b8ac497a-6e62-4b8b-a134-dc4a9677e136","tools":["Task","Bash","Edit","Glob","Grep","Read","ToolSearch","Write","mcp__zigame__check","mcp__zigame__list_entities","mcp__zigame__spawn"],"mcp_servers":[{"name":"zigame","status":"connected"}],"model":"claude-fable-5-1","permissionMode":"default","slash_commands":["init"],"terminal_slash_commands":[],"apiKeySource":"none","claude_code_version":"2.1.258","output_style":"default","agents":["general-purpose"],"skills":[],"plugins":[],"uuid":"7c2f5a4e-3b9c-4d1e-8f6a-2b1c3d4e5f60"}
;

test "system/init becomes an init event with session, model, mcp status and tool count" {
    var parsed = try parse(init_line);
    defer parsed.deinit();
    try expectEqual(@as(usize, 1), parsed.items().len);
    const init = parsed.items()[0].init;
    try expectEqualStrings("b8ac497a-6e62-4b8b-a134-dc4a9677e136", init.session_id);
    try expectEqualStrings("claude-fable-5-1", init.model);
    try expect(init.mcp_connected);
    try expectEqual(@as(u32, 11), init.tool_count);
}

test "init reports a failed zigame server as not connected even when another server is up" {
    var parsed = try parse(
        \\{"type":"system","subtype":"init","session_id":"s","tools":[],"mcp_servers":[{"name":"other","status":"connected"},{"name":"zigame","status":"failed"}],"model":"m"}
    );
    defer parsed.deinit();
    try expect(!parsed.items()[0].init.mcp_connected);
}

test "a text delta stream event becomes text_delta" {
    var parsed = try parse(
        \\{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"'ll load the zigame list_entities tool and call it."}},"session_id":"dc24d976-270f-451f-ae83-d2c7ae2a651c","parent_tool_use_id":null,"uuid":"0f5d1c2a-6b7e-4c8d-9e0f-1a2b3c4d5e6f"}
    );
    defer parsed.deinit();
    try expectEqual(@as(usize, 1), parsed.items().len);
    try expectEqualStrings("'ll load the zigame list_entities tool and call it.", parsed.items()[0].text_delta);
}

test "other stream events (message_start, content_block_start, input_json_delta, message_stop) produce nothing" {
    const lines = [_][]const u8{
        \\{"type":"stream_event","event":{"type":"message_start","message":{"model":"claude-fable-5-1","id":"msg_011Ceff1YEBKQpksJgcjtTWo","type":"message","role":"assistant","content":[],"stop_reason":null}},"session_id":"s","parent_tool_use_id":null}
        ,
        \\{"type":"stream_event","event":{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_01RXDiREZNpdH2tUnkyN3Ccz","name":"ToolSearch","input":{}}},"session_id":"s","parent_tool_use_id":null}
        ,
        \\{"type":"stream_event","event":{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"query\": \"select:mcp__zigame__list"}},"session_id":"s","parent_tool_use_id":null}
        ,
        \\{"type":"stream_event","event":{"type":"content_block_stop","index":1},"session_id":"s","parent_tool_use_id":null}
        ,
        \\{"type":"stream_event","event":{"type":"message_delta","delta":{"stop_reason":"tool_use","stop_sequence":null},"usage":{"input_tokens":2}},"session_id":"s","parent_tool_use_id":null}
        ,
        \\{"type":"stream_event","event":{"type":"message_stop"},"session_id":"s","parent_tool_use_id":null}
        ,
    };
    for (lines) |line| {
        var parsed = try parse(line);
        defer parsed.deinit();
        try expectEqual(@as(usize, 0), parsed.items().len);
    }
}

test "an assistant message yields assistant_text and tool_use events in order" {
    var parsed = try parse(
        \\{"type":"assistant","message":{"model":"claude-fable-5-1","id":"msg_011Ceff1YEBKQpksJgcjtTWo","type":"message","role":"assistant","content":[{"type":"text","text":"Counting."},{"type":"tool_use","id":"toolu_01ABC","name":"mcp__zigame__list_entities","input":{},"caller":{"type":"direct"}}],"stop_reason":null,"usage":{"input_tokens":2,"output_tokens":50}},"parent_tool_use_id":null,"session_id":"s","uuid":"u"}
    );
    defer parsed.deinit();
    try expectEqual(@as(usize, 2), parsed.items().len);
    try expectEqualStrings("Counting.", parsed.items()[0].assistant_text);
    const tool_use = parsed.items()[1].tool_use;
    try expectEqualStrings("toolu_01ABC", tool_use.id);
    try expectEqualStrings("mcp__zigame__list_entities", tool_use.name);
    try expectEqualStrings("{}", tool_use.input_json);
}

test "tool_use input is re-serialised as JSON" {
    var parsed = try parse(
        \\{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"toolu_01Sxfk4gQaqzzdyVx5QbfChw","name":"Bash","input":{"command":"echo hi","description":"Print hi"},"caller":{"type":"direct"}}]},"parent_tool_use_id":null,"session_id":"s"}
    );
    defer parsed.deinit();
    try expectEqualStrings("{\"command\":\"echo hi\",\"description\":\"Print hi\"}", parsed.items()[0].tool_use.input_json);
}

test "a line nested past 64 levels is not an event, and never reaches the re-serializer" {
    // A model's tool input is re-serialised; std.json.Stringify panics at depth
    // 257 under safety checks.
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(testing.allocator);
    try line.appendSlice(testing.allocator, "{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_use\",\"id\":\"t\",\"name\":\"Bash\",\"input\":{\"deep\":");
    try line.appendNTimes(testing.allocator, '[', 300);
    try line.appendNTimes(testing.allocator, ']', 300);
    try line.appendSlice(testing.allocator, "}}]},\"parent_tool_use_id\":null,\"session_id\":\"s\"}");
    try testing.expectError(error.InvalidJson, parse(line.items));
}

test "a user message with a tool_result becomes tool_result (string content)" {
    var parsed = try parse(
        \\{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_01HnNfRFrQJxtXXHfNXU71fp","type":"tool_result","content":"File created successfully at: D:\\proj\\hello.txt"}]},"parent_tool_use_id":null,"session_id":"ff5b202b-bfb8-4edc-a4cd-01caf4f4f51c","uuid":"918d261a-57db-48ef-a95d-25d2b4135ba3","timestamp":"2026-09-03T01:43:55.061Z","tool_use_result":{"type":"create","filePath":"D:\\proj\\hello.txt","content":"hi","structuredPatch":[],"originalFile":null,"userModified":false}}
    );
    defer parsed.deinit();
    try expectEqual(@as(usize, 1), parsed.items().len);
    const result = parsed.items()[0].tool_result;
    try expectEqualStrings("toolu_01HnNfRFrQJxtXXHfNXU71fp", result.tool_use_id);
    try expectEqualStrings("File created successfully at: D:\\proj\\hello.txt", result.content);
    try expect(!result.is_error);
}

test "tool_result block content joins text blocks and flags errors" {
    var parsed = try parse(
        \\{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_3","type":"tool_result","content":[{"type":"text","text":"line one"},{"type":"image","source":{"type":"base64","media_type":"image/png","data":"AAAA"}}],"is_error":true}]},"parent_tool_use_id":null,"session_id":"s"}
    );
    defer parsed.deinit();
    const result = parsed.items()[0].tool_result;
    try expectEqualStrings("line one\n[image]", result.content);
    try expect(result.is_error);
}

test "a tool_result's image block is carried as its file's bytes, not only as \"[image]\"" {
    // The shape Claude Code writes for the engine's `screenshot` (run 5's
    // transcript): the JSON text, then the PNG as a base64 image block.
    var parsed = try parse(
        \\{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_9","type":"tool_result","content":[{"type":"text","text":"{\"path\":\".zigame/screenshots/a.png\",\"width\":1280,\"height\":720}"},{"type":"image","source":{"type":"base64","media_type":"image/png","data":"iVBORw0KGgo="}}]}]},"session_id":"s"}
    );
    defer parsed.deinit();
    const result = parsed.items()[0].tool_result;
    try expectEqualStrings("\x89PNG\r\n\x1a\n", result.image);
    try expect(std.mem.endsWith(u8, result.content, "\n[image]"));
}

test "a tool_result with several pictures carries each, with the line of text right before it" {
    var parsed = try parse(
        \\{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_12","type":"tool_result","content":[{"type":"text","text":"3 moments\nall fine"},{"type":"image","data":"iVBORw0KGgo=","mimeType":"image/png"},{"type":"text","text":"2 jump, frame 60"},{"type":"image","data":"broken!","mimeType":"image/png"},{"type":"text","text":"3 land, frame 90"},{"type":"image","data":"AAAA","mimeType":"image/png"},{"type":"image","data":"AQID","mimeType":"image/png"}]}]},"session_id":"s"}
    );
    defer parsed.deinit();
    const result = parsed.items()[0].tool_result;
    // A report is no caption, and a picture that cannot be read is left out.
    try expectEqualStrings("\x89PNG\r\n\x1a\n", result.image);
    try expectEqualStrings("", result.image_caption);
    try expectEqual(@as(usize, 2), result.more_images.len);
    try expectEqualStrings("\x00\x00\x00", result.more_images[0].image);
    try expectEqualStrings("3 land, frame 90", result.more_images[0].caption);
    try expectEqualStrings("\x01\x02\x03", result.more_images[1].image);
    try expectEqualStrings("", result.more_images[1].caption);
}

test "an MCP-shaped image block (data beside its mimeType) is carried too, and bad base64 is no image" {
    var mcp_shape = try parse(
        \\{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_10","type":"tool_result","content":[{"type":"image","data":"iVBORw0KGgo=","mimeType":"image/png"}]}]},"session_id":"s"}
    );
    defer mcp_shape.deinit();
    try expectEqualStrings("\x89PNG\r\n\x1a\n", mcp_shape.items()[0].tool_result.image);
    var broken = try parse(
        \\{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_11","type":"tool_result","content":[{"type":"image","source":{"type":"base64","media_type":"image/png","data":"not base64 at all!"}}]}]},"session_id":"s"}
    );
    defer broken.deinit();
    try expectEqual(@as(usize, 0), broken.items()[0].tool_result.image.len);
}

test "a tool error result is a string wrapped in tool_use_error" {
    var parsed = try parse(
        \\{"type":"user","message":{"role":"user","content":[{"type":"tool_result","content":"<tool_use_error>Error calling tool (ToolSearch): Error: MCP tool mcp__zigame__approve (passed via --permission-prompt-tool) not found.</tool_use_error>","is_error":true,"tool_use_id":"toolu_01RXDiREZNpdH2tUnkyN3Ccz"}]},"parent_tool_use_id":null,"session_id":"dc24d976-270f-451f-ae83-d2c7ae2a651c","uuid":"u","timestamp":"2026-09-03T01:41:59.000Z"}
    );
    defer parsed.deinit();
    const result = parsed.items()[0].tool_result;
    try expect(result.is_error);
    try expect(std.mem.startsWith(u8, result.content, "<tool_use_error>"));
}

test "a replayed user turn (isReplay, no tool_result) produces nothing" {
    var parsed = try parse(
        \\{"type":"user","message":{"role":"user","content":[{"type":"text","text":"Call list_entities and reply with the entity count only."}]},"session_id":"b8ac497a-6e62-4b8b-a134-dc4a9677e136","parent_tool_use_id":null,"uuid":"c51878f4-aa19-4926-ab39-8c9d1d8b8738","timestamp":"2026-09-03T01:42:36.268Z","isReplay":true}
    );
    defer parsed.deinit();
    try expectEqual(@as(usize, 0), parsed.items().len);
    var string_form = try parse(
        \\{"type":"user","message":{"role":"user","content":"hello"},"parent_tool_use_id":null,"session_id":"s"}
    );
    defer string_form.deinit();
    try expectEqual(@as(usize, 0), string_form.items().len);
}

test "captured: ToolSearch loads a deferred MCP tool and answers with a tool_reference block" {
    var use = try parse(
        \\{"type":"assistant","message":{"model":"claude-fable-5-1","id":"msg_011Ceff4MuQKGkrPDsJ1xKKq","type":"message","role":"assistant","content":[{"type":"tool_use","id":"toolu_01Mnzwep2faeK6BnGdBJzXfi","name":"ToolSearch","input":{"query":"select:mcp__zigame__list_entities","max_results":1},"caller":{"type":"direct"}}],"stop_reason":null,"stop_sequence":null,"stop_details":null,"usage":{"input_tokens":2,"output_tokens":23},"diagnostics":null,"context_management":null},"parent_tool_use_id":null,"session_id":"b8ac497a-6e62-4b8b-a134-dc4a9677e136","uuid":"97808f25-5408-4f20-86f1-dc523dd7a0d8","timestamp":"2026-09-03T01:42:39.065Z","request_id":"req_011Ceff4KPbS5k8JhYEfnoat"}
    );
    defer use.deinit();
    try expectEqualStrings("ToolSearch", use.items()[0].tool_use.name);
    try expectEqualStrings("{\"query\":\"select:mcp__zigame__list_entities\",\"max_results\":1}", use.items()[0].tool_use.input_json);

    var result = try parse(
        \\{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_01Mnzwep2faeK6BnGdBJzXfi","content":[{"type":"tool_reference","tool_name":"mcp__zigame__list_entities"}]}]},"parent_tool_use_id":null,"session_id":"b8ac497a-6e62-4b8b-a134-dc4a9677e136","uuid":"4a68d112-a9c1-4969-82cc-d2e4894e7348","timestamp":"2026-09-03T01:42:39.484Z","tool_use_result":{"matches":["mcp__zigame__list_entities"],"query":"select:mcp__zigame__list_entities","total_deferred_tools":35}}
    );
    defer result.deinit();
    try expectEqualStrings("[tool_reference]", result.items()[0].tool_result.content);
    try expect(!result.items()[0].tool_result.is_error);
}

test "captured: an MCP tool call and its text-block result" {
    var use = try parse(
        \\{"type":"assistant","message":{"model":"claude-fable-5-1","id":"msg_011Ceff4ae7wF2FKUSRGVje2","type":"message","role":"assistant","content":[{"type":"tool_use","id":"toolu_01XWh2gLf9VwczrBRnCjwmbz","name":"mcp__zigame__list_entities","input":{},"caller":{"type":"direct"}}],"stop_reason":null},"parent_tool_use_id":null,"session_id":"b8ac497a-6e62-4b8b-a134-dc4a9677e136","uuid":"67f3bcc8-4262-4fe9-8657-55eb64f27bf3","timestamp":"2026-09-03T01:42:41.126Z","request_id":"req_011Ceff4Y1s2Nna5p78eMXhY","tool_use_meta":[{"id":"toolu_01XWh2gLf9VwczrBRnCjwmbz","display_name":"List Entities","server_display_name":"zigame"}]}
    );
    defer use.deinit();
    try expectEqualStrings("mcp__zigame__list_entities", use.items()[0].tool_use.name);
    try expectEqualStrings("{}", use.items()[0].tool_use.input_json);

    var result = try parse(
        \\{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_01XWh2gLf9VwczrBRnCjwmbz","type":"tool_result","content":[{"type":"text","text":"[{\"id\":1,\"name\":\"Main Camera\",\"components\":[\"Transform\",\"Camera\"]}]"}]}]},"parent_tool_use_id":null,"session_id":"b8ac497a-6e62-4b8b-a134-dc4a9677e136","uuid":"a9ecaed6-ebc5-4760-a484-964d6ae4bd6a","timestamp":"2026-09-03T01:42:41.710Z","tool_use_result":[{"type":"text","text":"[{\"id\":1,\"name\":\"Main Camera\",\"components\":[\"Transform\",\"Camera\"]}]"}]}
    );
    defer result.deinit();
    try expectEqualStrings("[{\"id\":1,\"name\":\"Main Camera\",\"components\":[\"Transform\",\"Camera\"]}]", result.items()[0].tool_result.content);
}

test "captured: a successful result carries text, turns, cost, duration and session" {
    var parsed = try parse(
        \\{"duration_api_ms":5544,"stop_reason":"end_turn","session_id":"b8ac497a-6e62-4b8b-a134-dc4a9677e136","total_cost_usd":0.28080750000000004,"usage":{"input_tokens":115,"output_tokens":124},"modelUsage":{},"permission_denials":[],"terminal_reason":"completed","fast_mode_state":"off","subagent_stats":{"spawned":0},"is_error":false,"num_turns":3,"subtype":"success","api_error_status":null,"result":"3","ttft_ms":2807,"type":"result","duration_ms":6729,"uuid":"dfc6b4b6-8d0b-4f3b-b4c3-8f81e3484a57","ttft_stream_ms":1737,"time_to_request_ms":229,"queued_turn_count":0}
    );
    defer parsed.deinit();
    const result = parsed.items()[0].result;
    try expect(result.ok);
    try expectEqualStrings("3", result.text);
    try expectEqual(@as(u32, 3), result.num_turns);
    try expectEqual(@as(u64, 6729), result.duration_ms);
    try expect(result.cost_usd > 0.28 and result.cost_usd < 0.29);
    try expectEqualStrings("b8ac497a-6e62-4b8b-a134-dc4a9677e136", result.session_id);
}

test "an error result is not ok and names the failure" {
    var parsed = try parse(
        \\{"type":"result","subtype":"error_max_turns","is_error":true,"duration_ms":10,"num_turns":3,"session_id":"s","total_cost_usd":0,"errors":["Reached max turns (3)"]}
    );
    defer parsed.deinit();
    const result = parsed.items()[0].result;
    try expect(!result.ok);
    try expectEqualStrings("Reached max turns (3)", result.text);
    // The step limit is a budget, not a failure: the chat says so and offers
    // to carry on.
    try expect(result.turn_limit);
    var bare = try parse(
        \\{"type":"result","subtype":"error_during_execution","is_error":true,"duration_ms":1,"num_turns":1,"session_id":"s"}
    );
    defer bare.deinit();
    try expectEqualStrings("error_during_execution", bare.items()[0].result.text);
    try expect(!bare.items()[0].result.turn_limit);
    try expect(!bare.items()[0].result.budget_limit);
}

test "captured: resuming a conversation that is gone is no turn's result" {
    var parsed = try parse(
        \\{"type":"result","subtype":"error_during_execution","duration_ms":0,"duration_api_ms":0,"is_error":true,"num_turns":0,"stop_reason":null,"session_id":"00000000-0000-4000-8000-000000000000","total_cost_usd":0,"usage":{"input_tokens":0,"output_tokens":0},"modelUsage":{},"permission_denials":[],"errors":["No conversation found with session ID: 00000000-0000-4000-8000-000000000000"],"startup_failure_reason":"resume_target_not_found","result_index":0}
    );
    defer parsed.deinit();
    try expectEqual(@as(usize, 0), parsed.items().len);
}

test "a result stopped by --max-budget-usd says its money limit ran out (a Turbo run's)" {
    // Claude Code 2.1.337's result schema: subtype error_max_budget_usd.
    var parsed = try parse(
        \\{"type":"result","subtype":"error_max_budget_usd","is_error":true,"duration_ms":10,"num_turns":4,"session_id":"s","total_cost_usd":5.02,"errors":[]}
    );
    defer parsed.deinit();
    const result = parsed.items()[0].result;
    try expect(!result.ok);
    try expect(result.budget_limit);
    try expect(!result.turn_limit);
    try expect(result.cost_usd > 5.0);
}

test "captured: an interrupted turn acknowledges, aborts the message and ends in an interrupted result" {
    var ack = try parse(
        \\{"type":"control_response","response":{"subtype":"success","request_id":"1","response":{"still_queued":[]}}}
    );
    defer ack.deinit();
    try expectEqual(@as(usize, 0), ack.items().len);

    var aborted = try parse(
        \\{"type":"assistant","message":{"model":"claude-fable-5-1","id":"msg_011CeffBbLyzp8AtLf72WGgz","type":"message","role":"assistant","content":[{"type":"text","text":"1"}],"stop_reason":null},"parent_tool_use_id":null,"session_id":"2277a97b-279c-497d-a716-4a7128bc0b7b","uuid":"946409f8-7420-4a12-aa77-42d416c820d8","timestamp":"2026-09-03T01:44:15.919Z","request_id":"req_011CeffBYdWogs3f8U55Bv8V","aborted":true}
    );
    defer aborted.deinit();
    try expectEqualStrings("1", aborted.items()[0].assistant_text);

    var marker = try parse(
        \\{"type":"user","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user]"}]},"parent_tool_use_id":null,"session_id":"2277a97b-279c-497d-a716-4a7128bc0b7b","uuid":"f6bb6034-fa4d-4b6d-9bee-39f5eacc9681","timestamp":"2026-09-03T01:44:15.924Z"}
    );
    defer marker.deinit();
    try expectEqual(@as(usize, 0), marker.items().len);

    var result = try parse(
        \\{"duration_api_ms":0,"stop_reason":null,"session_id":"2277a97b-279c-497d-a716-4a7128bc0b7b","total_cost_usd":0,"usage":{"input_tokens":0,"output_tokens":0},"modelUsage":{},"permission_denials":[],"terminal_reason":"aborted_streaming","fast_mode_state":"off","is_error":true,"num_turns":2,"subtype":"error_during_execution","errors":["[ede_diagnostic] result_type=user last_content_type=n/a stop_reason=null"],"type":"result","duration_ms":1611,"uuid":"6c0cb9ca-5abe-4ea3-985d-af71034d716e","queued_turn_count":0}
    );
    defer result.deinit();
    try expect(!result.items()[0].result.ok);
    try expectEqualStrings(stream.interrupted_text, result.items()[0].result.text);
    try expectEqual(@as(u32, 2), result.items()[0].result.num_turns);
}

test "system/api_retry becomes retry" {
    var parsed = try parse(
        \\{"type":"system","subtype":"api_retry","attempt":2,"max_retries":10,"retry_delay_ms":2000,"error":"rate_limit","error_status":429,"session_id":"s","uuid":"u"}
    );
    defer parsed.deinit();
    const retry = parsed.items()[0].retry;
    try expectEqual(@as(u32, 2), retry.attempt);
    try expectEqual(@as(u32, 10), retry.max_retries);
    try expectEqualStrings("rate_limit", retry.error_kind);
}

test "subagent traffic keeps its tool calls and its words apart from the main agent's, and drops its deltas" {
    var text = try parse(
        \\{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"inner"},{"type":"tool_use","id":"toolu_sub","name":"Read","input":{"file_path":"a.txt"}}]},"parent_tool_use_id":"toolu_parent","session_id":"s"}
    );
    defer text.deinit();
    try expectEqual(@as(usize, 2), text.items().len);
    try expectEqualStrings("inner", text.items()[0].subagent.text);
    try expectEqualStrings("toolu_sub", text.items()[1].tool_use.id);

    var delta = try parse(
        \\{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"inner"}},"parent_tool_use_id":"toolu_parent","session_id":"s"}
    );
    defer delta.deinit();
    try expectEqual(@as(usize, 0), delta.items().len);

    var result = try parse(
        \\{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_sub","type":"tool_result","content":"ok"}]},"parent_tool_use_id":"toolu_parent","session_id":"s"}
    );
    defer result.deinit();
    try expectEqual(@as(usize, 1), result.items().len);
}

test "captured: hook, status and rate-limit lines are ignored" {
    const lines = [_][]const u8{
        \\{"type":"system","subtype":"hook_started","hook_id":"bb68964f-19df-496c-b640-5b0549a29889","hook_name":"SessionStart:startup","hook_event":"SessionStart","uuid":"e4c68f2f-5862-4c06-94e4-4bd0af748238","session_id":"dc24d976-270f-451f-ae83-d2c7ae2a651c"}
        ,
        \\{"type":"system","subtype":"hook_response","hook_id":"bb68964f-19df-496c-b640-5b0549a29889","hook_name":"SessionStart:startup","hook_event":"SessionStart","output":"","stdout":"","stderr":"","exit_code":0,"outcome":"success","uuid":"f878941c-19e0-4b56-9068-4245fcf45e16","session_id":"dc24d976-270f-451f-ae83-d2c7ae2a651c"}
        ,
        \\{"type":"system","subtype":"status","status":"requesting","session_id":"dc24d976-270f-451f-ae83-d2c7ae2a651c","uuid":"8d965949-86e1-4d24-8c0c-c4a6a95eeae9"}
        ,
        \\{"type":"rate_limit_event","rate_limit_info":{"status":"allowed_warning","resetsAt":1788681600,"rateLimitType":"seven_day_overage_included","utilization":0.95,"isUsingOverage":false,"surpassedThreshold":0.75}}
        ,
        \\{"type":"system","subtype":"compact_boundary","compact_metadata":{"trigger":"auto","pre_tokens":1}}
        ,
        "",
        "   \r\n",
    };
    for (lines) |line| {
        var parsed = try parse(line);
        defer parsed.deinit();
        try expectEqual(@as(usize, 0), parsed.items().len);
    }
}

test "non-JSON and non-object lines are InvalidJson" {
    var list: std.ArrayList(api.Event) = .empty;
    defer list.deinit(testing.allocator);
    try testing.expectError(error.InvalidJson, stream.parseLine(testing.allocator, "not json", &list));
    try testing.expectError(error.InvalidJson, stream.parseLine(testing.allocator, "[1,2]", &list));
    try testing.expectError(error.InvalidJson, stream.parseLine(testing.allocator, "{\"no_type\":1}", &list));
    try expectEqual(@as(usize, 0), list.items.len);
}

test "freeEvents releases a mixed batch without leaks" {
    var list: std.ArrayList(api.Event) = .empty;
    try stream.parseLine(testing.allocator, init_line, &list);
    try stream.parseLine(testing.allocator,
        \\{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"a"},{"type":"tool_use","id":"t","name":"n","input":{"k":1}}]},"parent_tool_use_id":null}
    , &list);
    try stream.parseLine(testing.allocator,
        \\{"type":"result","subtype":"success","is_error":false,"result":"done","num_turns":1,"session_id":"s","duration_ms":1,"total_cost_usd":0}
    , &list);
    const events = try list.toOwnedSlice(testing.allocator);
    try expectEqual(@as(usize, 4), events.len);
    stream.freeEvents(testing.allocator, events);
}

// Lanes: a background `lane` subagent, captured from Claude
// Code 2.1.337 on 2026-12-10 (the L0 probe).
// Usage blocks and uuids are trimmed; every shape is verbatim.

test "captured: a subagent's start, progress and end are subagent events under its Agent call" {
    var started = try parse(
        \\{"type":"system","subtype":"task_started","task_id":"a9ecf2e505c9c3dc9","run_id":"0mxhvaxqj-ba812e3a","tool_use_id":"toolu_01WZrjxcmen3bsacdQ8BbUk5","description":"probe-a","subagent_type":"lane","is_backgrounded":true,"spawn_depth":1,"task_type":"local_agent","prompt":"Call mcp__stub__ping once","session_id":"79e440ed"}
    );
    defer started.deinit();
    try expectEqual(@as(usize, 1), started.items().len);
    const start = started.items()[0].subagent;
    try expectEqual(api.SubagentWhat.started, start.what);
    try expectEqualStrings("toolu_01WZrjxcmen3bsacdQ8BbUk5", start.parent_id);
    try expectEqualStrings("a9ecf2e505c9c3dc9", start.agent_id);
    try expectEqualStrings("probe-a", start.text);
    try expectEqualStrings("lane", start.kind);

    var progress = try parse(
        \\{"type":"system","subtype":"task_progress","task_id":"a9ecf2e505c9c3dc9","run_id":"0mxhvaxqj-ba812e3a","tool_use_id":"toolu_01WZrjxcmen3bsacdQ8BbUk5","description":"probe-a","subagent_type":"lane","usage":{"total_tokens":2079,"tool_uses":1,"duration_ms":1172},"last_tool_name":"mcp__stub__ping","session_id":"79e440ed"}
    );
    defer progress.deinit();
    try expectEqual(api.SubagentWhat.working, progress.items()[0].subagent.what);
    try expectEqualStrings("mcp__stub__ping", progress.items()[0].subagent.text);

    // `task_updated` repeats what the notification says: nothing.
    var updated = try parse(
        \\{"type":"system","subtype":"task_updated","task_id":"a9ecf2e505c9c3dc9","run_id":"0mxhvaxqj-ba812e3a","patch":{"status":"completed","end_time":1796925932728},"session_id":"79e440ed"}
    );
    defer updated.deinit();
    try expectEqual(@as(usize, 0), updated.items().len);

    var done = try parse(
        \\{"type":"system","subtype":"task_notification","task_id":"a9ecf2e505c9c3dc9","run_id":"0mxhvaxqj-ba812e3a","tool_use_id":"toolu_01WZrjxcmen3bsacdQ8BbUk5","status":"completed","output_file":"/tmp/x.output","summary":"pong text='hello from lane'","summary_is_report":true,"usage":{"total_tokens":2332,"tool_uses":1,"duration_ms":2180},"session_id":"79e440ed"}
    );
    defer done.deinit();
    try expectEqual(api.SubagentWhat.done, done.items()[0].subagent.what);
    try expectEqualStrings("pong text='hello from lane'", done.items()[0].subagent.text);
    try expectEqualStrings("toolu_01WZrjxcmen3bsacdQ8BbUk5", done.items()[0].subagent.parent_id);

    var failed = try parse(
        \\{"type":"system","subtype":"task_notification","task_id":"b1","tool_use_id":"toolu_b","status":"failed","summary":"the API call failed","session_id":"79e440ed"}
    );
    defer failed.deinit();
    try expectEqual(api.SubagentWhat.failed, failed.items()[0].subagent.what);
}

test "captured: a subagent's tool calls carry their Agent call, and its words are its own event" {
    var call = try parse(
        \\{"type":"assistant","message":{"model":"claude-haiku-5-5","id":"msg_011ChtVHHf54V2GWskitBLVZ","type":"message","role":"assistant","content":[{"type":"tool_use","id":"toolu_01FLLJphZkp4zxnmkr5SeaqQ","name":"mcp__stub__ping","input":{"text":"hello from lane","lane":"model-wrote-this"},"caller":{"type":"direct"}}],"container":null,"stop_reason":null},"parent_tool_use_id":"toolu_01WZrjxcmen3bsacdQ8BbUk5","agent_id":"a9ecf2e505c9c3dc9","session_id":"79e440ed","subagent_type":"lane","task_description":"probe-a"}
    );
    defer call.deinit();
    try expectEqual(@as(usize, 1), call.items().len);
    try expectEqualStrings("toolu_01WZrjxcmen3bsacdQ8BbUk5", call.items()[0].tool_use.parent_id);

    var answer = try parse(
        \\{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_01FLLJphZkp4zxnmkr5SeaqQ","type":"tool_result","content":[{"type":"text","text":"pong"}]}]},"parent_tool_use_id":"toolu_01WZrjxcmen3bsacdQ8BbUk5","agent_id":"a9ecf2e505c9c3dc9","session_id":"79e440ed","tool_result_meta":[{"id":"toolu_01FLLJphZkp4zxnmkr5SeaqQ","permission_decision":{"decision":"accept","source":"config","reason_type":"rule"},"input_changed":true}],"subagent_type":"lane","task_description":"probe-a"}
    );
    defer answer.deinit();
    try expectEqualStrings("toolu_01WZrjxcmen3bsacdQ8BbUk5", answer.items()[0].tool_result.parent_id);

    var words = try parse(
        \\{"type":"assistant","message":{"model":"claude-haiku-5-5","id":"msg_011ChtVHNLMPkWninCixVd1G","type":"message","role":"assistant","content":[{"type":"text","text":"pong text='hello from lane'"}],"container":null,"stop_reason":null},"parent_tool_use_id":"toolu_01WZrjxcmen3bsacdQ8BbUk5","agent_id":"a9ecf2e505c9c3dc9","session_id":"79e440ed","subagent_type":"lane","task_description":"probe-a"}
    );
    defer words.deinit();
    try expectEqual(@as(usize, 1), words.items().len);
    const said = words.items()[0].subagent;
    try expectEqual(api.SubagentWhat.said, said.what);
    try expectEqualStrings("pong text='hello from lane'", said.text);
    try expectEqualStrings("a9ecf2e505c9c3dc9", said.agent_id);

    // The main agent's own calls have no Agent call over them.
    var main = try parse(
        \\{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"toolu_main","name":"Agent","input":{"description":"probe-a","prompt":"p","subagent_type":"lane"}}]},"parent_tool_use_id":null,"session_id":"s"}
    );
    defer main.deinit();
    try expectEqualStrings("", main.items()[0].tool_use.parent_id);
}

test "captured: the turn a finished background subagent starts is marked, and its usage counts every model's tokens since the last result" {
    var first = try parse(
        \\{"type":"result","subtype":"success","is_error":false,"result":"Launched.","num_turns":2,"total_cost_usd":0.00163979,"duration_ms":4000,"session_id":"79e440ed","usage":{"input_tokens":4,"cache_creation_input_tokens":7388,"cache_read_input_tokens":6979,"output_tokens":184},"model_usage_since_last_result":{"claude-haiku-5-5":{"inputTokens":4,"outputTokens":184,"cacheReadInputTokens":6979,"cacheCreationInputTokens":7388,"webSearchRequests":0,"costUSD":0.00163979}},"origin":null,"subagent_stats":{"spawned":1,"completed":0,"failed":0}}
    );
    defer first.deinit();
    try expect(!first.items()[0].result.background);
    try expectEqual(@as(u64, 4 + 7388 + 6979), first.items()[0].result.usage.?.input_tokens);

    var second = try parse(
        \\{"type":"result","subtype":"success","is_error":false,"result":"pong","num_turns":1,"total_cost_usd":0.00225133,"duration_ms":2000,"session_id":"79e440ed","usage":{"input_tokens":2,"cache_creation_input_tokens":659,"cache_read_input_tokens":7388,"output_tokens":58},"model_usage_since_last_result":{"claude-haiku-5-5":{"inputTokens":6,"outputTokens":201,"cacheReadInputTokens":9464,"cacheCreationInputTokens":2931,"webSearchRequests":0,"costUSD":0.00061154},"claude-opus-5-5":{"inputTokens":1,"outputTokens":10,"cacheReadInputTokens":0,"cacheCreationInputTokens":0,"costUSD":0.0001}},"origin":{"kind":"task-notification","producer":"session-task","runId":"0mxhvaxqj-ba812e3a"},"subagent_stats":{"spawned":1,"completed":1,"failed":0}}
    );
    defer second.deinit();
    const result = second.items()[0].result;
    try expect(result.background);
    // The subagent's tokens are in it: the main loop's `usage` alone says 58 out.
    try expectEqual(@as(u64, 211), result.usage.?.output_tokens);
    try expectEqual(@as(u64, 6 + 9464 + 2931 + 1), result.usage.?.input_tokens);
    try expectEqual(@as(u64, 9464), result.usage.?.cached_input_tokens);
    // `subagent_stats`: one spawned and still working when the first ended,
    // none once it reported back.
    try expectEqual(@as(u32, 1), first.items()[0].result.subagents);
    try expectEqual(@as(u32, 0), result.subagents);
}

test "captured: the Agent call's own result says when its subagent went on in the background" {
    var launched = try parse(
        \\{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_agent_a","type":"tool_result","content":[{"type":"text","text":"Async agent launched successfully."}]}]},"parent_tool_use_id":null,"session_id":"79e440ed","tool_use_result":{"isAsync":true,"status":"async_launched","agentId":"a9ecf2e505c9c3dc9","description":"probe-a"}}
    );
    defer launched.deinit();
    try expect(launched.items()[0].tool_result.async_launched);

    // A finished one set to work again by a message (2.1.346).
    var resumed = try parse(
        \\{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_send","type":"tool_result","content":[{"type":"text","text":"{\"success\":true,\"message\":\"Resuming agent a972aae\"}"}]}]},"parent_tool_use_id":null,"session_id":"79e440ed","tool_use_result":{"success":true,"message":"Resuming agent a972aae","resumedAgentId":"a972aae3e6907af84"}}
    );
    defer resumed.deinit();
    try expect(resumed.items()[0].tool_result.async_launched);

    var finished = try parse(
        \\{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_agent_b","type":"tool_result","content":"pong"}]},"parent_tool_use_id":null,"session_id":"79e440ed","tool_use_result":{"status":"completed","agentId":"b1"}}
    );
    defer finished.deinit();
    try expect(!finished.items()[0].tool_result.async_launched);
}

test "a subagent batch frees without leaks" {
    var list: std.ArrayList(api.Event) = .empty;
    try stream.parseLine(testing.allocator,
        \\{"type":"system","subtype":"task_started","task_id":"a1","tool_use_id":"toolu_p","description":"d","subagent_type":"lane"}
    , &list);
    try stream.parseLine(testing.allocator,
        \\{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"a"},{"type":"tool_use","id":"t","name":"n","input":{}}]},"parent_tool_use_id":"toolu_p","agent_id":"a1"}
    , &list);
    try stream.parseLine(testing.allocator,
        \\{"type":"user","message":{"role":"user","content":[{"tool_use_id":"t","type":"tool_result","content":"ok"}]},"parent_tool_use_id":"toolu_p","agent_id":"a1"}
    , &list);
    const events = try list.toOwnedSlice(testing.allocator);
    try expectEqual(@as(usize, 4), events.len);
    stream.freeEvents(testing.allocator, events);
}

// ─── The startup answers (Claude Code 2.1.346, 2026-12-14) ──────────────────

/// The answer to `initialize`, trimmed to the fields read (models verbatim in shape).
const startup_initialize_answer =
    \\{"type":"control_response","response":{"subtype":"success","request_id":"zigame-startup-initialize","response":{"commands":[],"models":[{"value":"default","resolvedModel":"claude-opus-5-5","displayName":"Default (recommended)","supportsEffort":true},{"value":"sonnet","resolvedModel":"claude-sonnet-5-5","displayName":"Sonnet"}],"session_state":"idle"}}}
;

fn startupModel(line: []const u8, chosen: ?[]const u8) !?[]u8 {
    const answer = (try stream.parseStartupAnswer(testing.allocator, line, chosen)) orelse return error.TestExpectedAnswer;
    var initialized = answer.initialized;
    initialized.models.deinit();
    return initialized.model;
}

test "the initialize answer lists every model the CLI offers, its default apart" {
    var answer = (try stream.parseStartupAnswer(testing.allocator, startup_initialize_answer, null)) orelse return error.TestExpectedAnswer;
    defer if (answer.initialized.model) |model| testing.allocator.free(model);
    defer answer.initialized.models.deinit();
    const offered = answer.initialized.models;
    try expectEqual(@as(usize, 1), offered.models.len);
    try expectEqualStrings("sonnet", offered.models[0].value);
    try expectEqualStrings("Default (recommended)", offered.default.?.display_name);
}

test "the initialize answer names the model the session runs: the chosen one's entry, else default's" {
    const default = (try startupModel(startup_initialize_answer, null)).?;
    defer testing.allocator.free(default);
    try expectEqualStrings("claude-opus-5-5", default);
    const chosen = (try startupModel(startup_initialize_answer, "sonnet")).?;
    defer testing.allocator.free(chosen);
    try expectEqualStrings("claude-sonnet-5-5", chosen);
    // A model the list does not name (a full id) is itself the model.
    const unlisted = (try startupModel(startup_initialize_answer, "claude-haiku-5-5")).?;
    defer testing.allocator.free(unlisted);
    try expectEqualStrings("claude-haiku-5-5", unlisted);
    // An error answer from a CLI that knows no initialize names nothing.
    try expectEqual(@as(?[]u8, null), try startupModel(
        \\{"type":"control_response","response":{"subtype":"error","request_id":"zigame-startup-initialize","error":"unknown subtype"}}
    , null));
}

fn startupMcp(line: []const u8) !stream.McpStatus {
    const answer = (try stream.parseStartupAnswer(testing.allocator, line, null)) orelse return error.TestExpectedAnswer;
    return answer.mcp_status;
}

test "the mcp_status answer says whether the engine's server connected, or still is connecting" {
    try expectEqual(stream.McpStatus.connected, try startupMcp(
        \\{"type":"control_response","response":{"subtype":"success","request_id":"zigame-startup-mcp-status","response":{"mcpServers":[{"name":"other","status":"failed"},{"name":"zigame","status":"connected","transport":"http"}]}}}
    ));
    try expectEqual(stream.McpStatus.not_connected, try startupMcp(
        \\{"type":"control_response","response":{"subtype":"success","request_id":"zigame-startup-mcp-status","response":{"mcpServers":[{"name":"other","status":"connected"},{"name":"zigame","status":"failed","error":"ECONNREFUSED"}]}}}
    ));
    try expectEqual(stream.McpStatus.pending, try startupMcp(
        \\{"type":"control_response","response":{"subtype":"success","request_id":"zigame-startup-mcp-status","response":{"mcpServers":[{"name":"zigame","status":"pending"}]}}}
    ));
    try expectEqual(stream.McpStatus.not_connected, try startupMcp(
        \\{"type":"control_response","response":{"subtype":"error","request_id":"zigame-startup-mcp-status","error":"unknown subtype"}}
    ));
}

test "any other line is not a startup answer" {
    const others = [_][]const u8{
        \\{"type":"control_response","response":{"subtype":"success","request_id":"7","response":{}}}
        ,
        \\{"type":"system","subtype":"init","session_id":"zigame-startup-initialize","model":"m"}
        ,
        "zigame-startup-initialize, but not JSON",
        "",
    };
    for (others) |line| try expectEqual(@as(?stream.StartupAnswer, null), try stream.parseStartupAnswer(testing.allocator, line, null));
}
