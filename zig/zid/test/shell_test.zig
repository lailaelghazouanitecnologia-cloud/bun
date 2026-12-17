//! Shell tests: lexer, parser, builtins, interpreter, completions.
//!
//! Every test uses std.testing.allocator, so any leak fails the test.

const std = @import("std");
const testing = std.testing;
const zid = @import("zid");
const shell = zid.shell;

const Lexer = shell.Lexer;
const Token = shell.Token;
const Parser = shell.Parser;
const Node = shell.Node;
const Interpreter = shell.Interpreter;

// ============ HELPERS ============

/// Run `cmd` in `interp` and check stdout + exit code. Frees the result.
fn expectExec(interp: *Interpreter, cmd: []const u8, expected_stdout: []const u8, expected_code: u8) !void {
    const result = try interp.exec(cmd);
    defer result.deinit(testing.allocator);
    try testing.expectEqualStrings(expected_stdout, result.stdout);
    try testing.expectEqual(expected_code, result.exit_code);
}

/// Parse `input` with an arena (the AST is arena-owned by design).
fn parseScript(arena: std.mem.Allocator, input: []const u8) !Node.Script {
    var lexer = Lexer.init(arena, input);
    const tokens = try lexer.tokenize();
    var parser = Parser.init(arena, tokens);
    return try parser.parse();
}

// ============ LEXER ============

test "lexer: simple command" {
    var lexer = Lexer.init(testing.allocator, "echo hello world");
    defer lexer.deinit();
    const tokens = try lexer.tokenize();

    try testing.expectEqual(@as(usize, 4), tokens.len); // 3 words + eof
    try testing.expectEqual(Token.Kind.word, tokens[0].kind);
    try testing.expectEqualStrings("echo", tokens[0].text);
    try testing.expectEqual(Token.Kind.eof, tokens[3].kind);
}

test "lexer: pipe" {
    var lexer = Lexer.init(testing.allocator, "ls | grep foo");
    defer lexer.deinit();
    const tokens = try lexer.tokenize();

    try testing.expectEqual(@as(usize, 5), tokens.len);
    try testing.expectEqual(Token.Kind.pipe, tokens[1].kind);
}

test "lexer: variables" {
    var lexer = Lexer.init(testing.allocator, "echo $HOME ${PATH}");
    defer lexer.deinit();
    const tokens = try lexer.tokenize();

    try testing.expectEqual(Token.Kind.variable, tokens[1].kind);
    try testing.expectEqualStrings("$HOME", tokens[1].text);
    try testing.expectEqual(Token.Kind.variable, tokens[2].kind);
    try testing.expectEqualStrings("${PATH}", tokens[2].text);
}

test "lexer: special parameters" {
    var lexer = Lexer.init(testing.allocator, "echo $? $$ $1");
    defer lexer.deinit();
    const tokens = try lexer.tokenize();

    try testing.expectEqualStrings("$?", tokens[1].text);
    try testing.expectEqualStrings("$$", tokens[2].text);
    try testing.expectEqualStrings("$1", tokens[3].text);
}

test "lexer: redirects" {
    var lexer = Lexer.init(testing.allocator, "cmd > a >> b < c 2> d &> e 2>&1");
    defer lexer.deinit();
    const tokens = try lexer.tokenize();

    try testing.expectEqual(Token.Kind.redirect_out, tokens[1].kind);
    try testing.expectEqual(Token.Kind.redirect_append, tokens[3].kind);
    try testing.expectEqual(Token.Kind.redirect_in, tokens[5].kind);
    try testing.expectEqual(Token.Kind.redirect_err, tokens[7].kind);
    try testing.expectEqual(Token.Kind.redirect_both, tokens[9].kind);
    try testing.expectEqual(Token.Kind.redirect_fd, tokens[11].kind);
}

test "lexer: globs" {
    var lexer = Lexer.init(testing.allocator, "ls *.zig src/*.zig file?.txt");
    defer lexer.deinit();
    const tokens = try lexer.tokenize();

    try testing.expectEqual(Token.Kind.glob, tokens[1].kind);
    try testing.expectEqual(Token.Kind.glob, tokens[2].kind);
    try testing.expectEqual(Token.Kind.glob, tokens[3].kind);
}

test "lexer: strings" {
    var lexer = Lexer.init(testing.allocator, "echo \"hello world\" 'raw' `pwd`");
    defer lexer.deinit();
    const tokens = try lexer.tokenize();

    try testing.expectEqual(Token.Kind.string, tokens[1].kind);
    try testing.expectEqualStrings("\"hello world\"", tokens[1].text);
    try testing.expectEqual(Token.Kind.raw_string, tokens[2].kind);
    try testing.expectEqual(Token.Kind.backtick, tokens[3].kind);
}

test "lexer: operators" {
    var lexer = Lexer.init(testing.allocator, "a && b || c ; d &");
    defer lexer.deinit();
    const tokens = try lexer.tokenize();

    try testing.expectEqual(Token.Kind.and_op, tokens[1].kind);
    try testing.expectEqual(Token.Kind.or_op, tokens[3].kind);
    try testing.expectEqual(Token.Kind.semicolon, tokens[5].kind);
    try testing.expectEqual(Token.Kind.background, tokens[7].kind);
}

test "lexer: empty input yields only eof" {
    var lexer = Lexer.init(testing.allocator, "   ");
    defer lexer.deinit();
    const tokens = try lexer.tokenize();

    try testing.expectEqual(@as(usize, 1), tokens.len);
    try testing.expectEqual(Token.Kind.eof, tokens[0].kind);
}

// ============ PARSER ============

test "parser: each word token is a separate word" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const script = try parseScript(arena.allocator(), "echo hello world");

    try testing.expectEqual(@as(usize, 1), script.statements.len);
    const cmd = script.statements[0].pipeline.commands[0];
    try testing.expectEqual(@as(usize, 3), cmd.words.len);
    try testing.expectEqualStrings("hello", cmd.words[1].parts[0].literal);
}

test "parser: pipeline" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const script = try parseScript(arena.allocator(), "ls -la | grep foo | wc -l");

    try testing.expectEqual(@as(usize, 3), script.statements[0].pipeline.commands.len);
}

test "parser: redirect is not a word" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const script = try parseScript(arena.allocator(), "echo hello > out.txt");

    const cmd = script.statements[0].pipeline.commands[0];
    try testing.expectEqual(@as(usize, 2), cmd.words.len);
    try testing.expectEqual(@as(usize, 1), cmd.redirects.len);
    try testing.expectEqual(Node.RedirectKind.output, cmd.redirects[0].kind);
}

test "parser: chain" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const script = try parseScript(arena.allocator(), "cmd1 && cmd2 || cmd3");

    const first = script.statements[0].next orelse return error.TestExpectedChain;
    try testing.expectEqual(Node.ChainOp.and_then, first.op);
    const second = first.next orelse return error.TestExpectedChain;
    try testing.expectEqual(Node.ChainOp.or_else, second.op);
}

test "parser: semicolon separates statements" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const script = try parseScript(arena.allocator(), "echo a; echo b");

    try testing.expectEqual(@as(usize, 2), script.statements.len);
}

test "parser: quoted string keeps inner text" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const script = try parseScript(arena.allocator(), "echo \"a b\"");

    const word = script.statements[0].pipeline.commands[0].words[1];
    try testing.expectEqualStrings("a b", word.parts[0].quoted);
}

// ============ BUILTINS ============

test "builtins: registry" {
    for ([_][]const u8{ "echo", "cd", "pwd", "ls", "cat", "export", "env", "true", "false", "test", "[" }) |name| {
        try testing.expect(shell.isBuiltin(name));
    }
    try testing.expect(!shell.isBuiltin("definitely-not-a-builtin"));
}

test "builtins: echo via Context" {
    var env_map = std.process.EnvMap.init(testing.allocator);
    defer env_map.deinit();

    var ctx = shell.Context.init(testing.allocator, &.{ "hello", "world" }, &env_map, "/tmp");
    defer ctx.deinit();

    const result = shell.getBuiltin("echo").?.func(&ctx);
    try testing.expectEqual(@as(u8, 0), result.exit_code);
    try testing.expectEqualStrings("hello world\n", result.stdout);
}

// ============ INTERPRETER ============

test "interpreter: glob matching" {
    const globMatch = shell.interpreter.globMatch;
    try testing.expect(globMatch("*.zig", "test.zig"));
    try testing.expect(!globMatch("*.zig", "test.txt"));
    try testing.expect(globMatch("test?.zig", "test1.zig"));
    try testing.expect(!globMatch("test?.zig", "test12.zig"));
    try testing.expect(globMatch("*", "anything"));
    try testing.expect(globMatch("foo*bar", "fooxyzbar"));
}

test "interpreter: echo" {
    var interp = try Interpreter.init(testing.allocator);
    defer interp.deinit();
    try expectExec(&interp, "echo hello", "hello\n", 0);
    try expectExec(&interp, "echo -n hello", "hello", 0);
}

test "interpreter: reusing one interpreter does not leak" {
    var interp = try Interpreter.init(testing.allocator);
    defer interp.deinit();
    for (0..20) |_| {
        try expectExec(&interp, "echo a | cat", "a\n", 0);
    }
}

test "interpreter: pipe through builtins" {
    var interp = try Interpreter.init(testing.allocator);
    defer interp.deinit();
    try expectExec(&interp, "echo hello | cat", "hello\n", 0);
    try expectExec(&interp, "seq 3 | sort -r", "3\n2\n1\n", 0);
    try expectExec(&interp, "seq 3 | sort -r | sort", "1\n2\n3\n", 0);
}

test "interpreter: variables" {
    var interp = try Interpreter.init(testing.allocator);
    defer interp.deinit();
    try interp.env.put("TEST_VAR", "hello");

    try expectExec(&interp, "echo $TEST_VAR", "hello\n", 0);
    try expectExec(&interp, "echo ${TEST_VAR}", "hello\n", 0);
    try expectExec(&interp, "echo \"say $TEST_VAR\"", "say hello\n", 0);
    try expectExec(&interp, "echo 'no $TEST_VAR'", "no $TEST_VAR\n", 0);
    try expectExec(&interp, "echo $UNDEFINED_ZID_VAR_XYZ", "\n", 0);
}

test "interpreter: export sets a variable" {
    var interp = try Interpreter.init(testing.allocator);
    defer interp.deinit();
    try expectExec(&interp, "export ZID_T=42", "", 0);
    try expectExec(&interp, "echo $ZID_T", "42\n", 0);
}

test "interpreter: $? reports last exit code" {
    var interp = try Interpreter.init(testing.allocator);
    defer interp.deinit();
    try expectExec(&interp, "false; echo $?", "1\n", 0);
    try expectExec(&interp, "true; echo $?", "0\n", 0);
}

test "interpreter: && and ||" {
    var interp = try Interpreter.init(testing.allocator);
    defer interp.deinit();
    try expectExec(&interp, "true && echo yes", "yes\n", 0);
    try expectExec(&interp, "false && echo yes", "", 1);
    try expectExec(&interp, "false || echo fallback", "fallback\n", 0);
    try expectExec(&interp, "true || echo no", "", 0);
}

test "interpreter: semicolon runs both statements" {
    var interp = try Interpreter.init(testing.allocator);
    defer interp.deinit();
    try expectExec(&interp, "echo a; echo b", "a\nb\n", 0);
}

test "interpreter: backtick substitution keeps earlier output" {
    var interp = try Interpreter.init(testing.allocator);
    defer interp.deinit();
    try expectExec(&interp, "echo a; echo `echo b`", "a\nb\n", 0);
}

test "interpreter: external command" {
    var interp = try Interpreter.init(testing.allocator);
    defer interp.deinit();
    // `printf` exists on any POSIX system; `printf` is also a builtin, so use `expr`.
    try expectExec(&interp, "expr 2 + 3", "5\n", 0);
}

test "interpreter: unknown command exits 127" {
    var interp = try Interpreter.init(testing.allocator);
    defer interp.deinit();
    const result = try interp.exec("zid-no-such-command-xyz");
    defer result.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 127), result.exit_code);
}

test "interpreter: > and >> redirects" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realpathAlloc(testing.allocator, ".");
    defer testing.allocator.free(dir);

    var interp = try Interpreter.init(testing.allocator);
    defer interp.deinit();

    const write_cmd = try std.fmt.allocPrint(testing.allocator, "echo one > {s}/out.txt", .{dir});
    defer testing.allocator.free(write_cmd);
    const append_cmd = try std.fmt.allocPrint(testing.allocator, "echo two >> {s}/out.txt", .{dir});
    defer testing.allocator.free(append_cmd);

    try expectExec(&interp, write_cmd, "", 0);
    try expectExec(&interp, append_cmd, "", 0);

    const content = try tmp.dir.readFileAlloc(testing.allocator, "out.txt", 1024);
    defer testing.allocator.free(content);
    try testing.expectEqualStrings("one\ntwo\n", content);
}

test "interpreter: glob expansion is sorted" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "b.zig", "a.zig", "c.txt" }) |name| {
        const f = try tmp.dir.createFile(name, .{});
        f.close();
    }
    const dir = try tmp.dir.realpathAlloc(testing.allocator, ".");
    defer testing.allocator.free(dir);

    var interp = try Interpreter.init(testing.allocator);
    defer interp.deinit();

    const cmd = try std.fmt.allocPrint(testing.allocator, "echo {s}/*.zig", .{dir});
    defer testing.allocator.free(cmd);
    const expected = try std.fmt.allocPrint(testing.allocator, "{s}/a.zig {s}/b.zig\n", .{ dir, dir });
    defer testing.allocator.free(expected);

    try expectExec(&interp, cmd, expected, 0);
}

test "interpreter: cd updates cwd" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realpathAlloc(testing.allocator, ".");
    defer testing.allocator.free(dir);

    // `cd` changes the process cwd; restore it for other tests.
    const original = try std.process.getCwdAlloc(testing.allocator);
    defer testing.allocator.free(original);
    defer std.posix.chdir(original) catch {};

    var interp = try Interpreter.init(testing.allocator);
    defer interp.deinit();

    const cmd = try std.fmt.allocPrint(testing.allocator, "cd {s}", .{dir});
    defer testing.allocator.free(cmd);
    try expectExec(&interp, cmd, "", 0);
    try testing.expectEqualStrings(dir, interp.cwd);

    try expectExec(&interp, "cd /zid/no/such/dir", "", 1);
    try testing.expectEqualStrings(dir, interp.cwd);
}

// ============ CONVENIENCE API ============

test "api: exec" {
    const result = try shell.exec(testing.allocator, "echo test");
    defer result.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 0), result.exit_code);
    try testing.expectEqualStrings("test\n", result.stdout);
}

test "api: run returns owned stdout" {
    const output = try shell.run(testing.allocator, "echo hello");
    defer testing.allocator.free(output);
    try testing.expectEqualStrings("hello\n", output);
}

test "api: run fails on non-zero exit" {
    try testing.expectError(error.CommandFailed, shell.run(testing.allocator, "false"));
}

test "api: system returns exit code" {
    try testing.expectEqual(@as(u8, 0), try shell.system(testing.allocator, "true"));
    try testing.expectEqual(@as(u8, 1), try shell.system(testing.allocator, "false"));
}

test "api: hasCommand" {
    try testing.expect(shell.hasCommand(testing.allocator, "echo")); // builtin
    try testing.expect(shell.hasCommand(testing.allocator, "cd")); // builtin
    try testing.expect(!shell.hasCommand(testing.allocator, "zid-no-such-command-xyz"));
}

// ============ COMPLETIONS ============

test "completions: ShellType.fromString" {
    try testing.expectEqual(shell.ShellType.bash, shell.ShellType.fromString("/bin/bash"));
    try testing.expectEqual(shell.ShellType.zsh, shell.ShellType.fromString("/usr/bin/zsh"));
    try testing.expectEqual(shell.ShellType.fish, shell.ShellType.fromString("/usr/local/bin/fish"));
}

fn generated(sh: shell.ShellType, buf: []u8) ![]const u8 {
    var fbs = std.io.fixedBufferStream(buf);
    try shell.generateCompletions(sh, fbs.writer());
    return fbs.getWritten();
}

test "completions: bash" {
    var buf: [16384]u8 = undefined;
    const out = try generated(.bash, &buf);
    try testing.expect(std.mem.indexOf(u8, out, "_zid_completions") != null);
    try testing.expect(std.mem.indexOf(u8, out, "complete -F") != null);
}

test "completions: zsh" {
    var buf: [16384]u8 = undefined;
    const out = try generated(.zsh, &buf);
    try testing.expect(std.mem.indexOf(u8, out, "#compdef zid") != null);
    try testing.expect(std.mem.indexOf(u8, out, "_describe") != null);
}

test "completions: fish" {
    var buf: [16384]u8 = undefined;
    const out = try generated(.fish, &buf);
    try testing.expect(std.mem.indexOf(u8, out, "complete -c zid") != null);
}

test "completions: every zid command appears in each shell script" {
    var buf: [16384]u8 = undefined;
    for ([_]shell.ShellType{ .bash, .zsh, .fish }) |sh| {
        const out = try generated(sh, &buf);
        for (shell.completions.zid_commands) |cmd| {
            if (std.mem.indexOf(u8, out, cmd.name) == null) {
                std.debug.print("{s} completions missing command '{s}'\n", .{ @tagName(sh), cmd.name });
                return error.TestMissingCommand;
            }
        }
    }
}
