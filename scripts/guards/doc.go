// Package guards holds the source guard tests of the Koala repository.
//
// A guard test does not exercise a feature. It reads source files, documents
// and configuration, and fails when one kind of mistake appears: a document
// names a file that does not exist, a protocol message is missing from the
// reference, a test uses a real network address, and so on. Everything a
// guard checks is read from the files at run time; deliberate exceptions live
// in testdata/ with a reason on every line. See README.md for each guard.
//
// Run with `cd scripts/guards && go test -count=1 ./...`, or `make guards`
// from the repository root. -count=1 matters: the go test cache only notices
// changes to files inside this module, not to the repository files the
// guards read. The guards use only the Go standard library and never call
// git, so they run the same way in the private and the public repository.
package guards
