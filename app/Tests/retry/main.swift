import Foundation

// macOS CI self-test for the network retry: a blip is survived, a real outage still fails, and every attempt is
// logged with its number so the two read differently in a build log. Nothing here really waits.
// usage: retrytest

var failures: [String] = []
func check(_ ok: Bool, _ what: String) {
    print("\(ok ? "ok  " : "FAIL") \(what)")
    if !ok { failures.append(what) }
}
struct Boom: Error, CustomStringConvertible { var description: String { "boom" } }

// Succeeds on the third attempt.
var calls = 0
var log: [String] = []
do {
    let value: String = try Retry.run("download Nuke.zip", log: { log.append($0) }, sleep: { _ in }) { attempt in
        calls += 1
        if attempt < 3 { throw Boom() }
        return "ok"
    }
    check(value == "ok", "a call that succeeds on the third attempt returns its value")
    check(calls == 3, "it was attempted three times, got \(calls)")
    check(log.count == 2, "two retry lines were logged, got \(log.count)")
    check(log.first?.contains("attempt 1 of 3 failed") == true, "the first line names the attempt and the failure, got \(log.first ?? "")")
    check(log.first?.contains("download Nuke.zip") == true, "and the work it was doing, so the log says which package")
} catch {
    check(false, "a call that succeeds on the third attempt throws: \(error)")
}

// Every attempt fails: the error surfaces, and the last line says it gave up.
var alwaysCalls = 0
var alwaysLog: [String] = []
do {
    _ = try Retry.run("download ZIPFoundation.zip", log: { alwaysLog.append($0) }, sleep: { _ in }) { _ -> String in
        alwaysCalls += 1
        throw Boom()
    }
    check(false, "an operation that always fails throws")
} catch {
    check(alwaysCalls == 3, "it was attempted three times before giving up, got \(alwaysCalls)")
    check(alwaysLog.last?.contains("giving up") == true, "and the log says it gave up, got \(alwaysLog.last ?? "")")
}

// A first-attempt success logs nothing.
var quiet: [String] = []
do {
    let v: String = try Retry.run("GET contents", log: { quiet.append($0) }, sleep: { _ in }) { _ in "fine" }
    check(v == "fine" && quiet.isEmpty, "a call that works first time logs no retry line, got \(quiet.count)")
} catch {
    check(false, "a call that works first time throws: \(error)")
}

if failures.isEmpty {
    print("RETRYTEST OK")
} else {
    print("RETRYTEST FAILED: \(failures.count) check(s)")
    exit(1)
}
