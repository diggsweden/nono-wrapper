// SPDX-FileCopyrightText: 2026 Digg - Agency for Digital Government
// SPDX-License-Identifier: EUPL-1.2 OR GPL-3.0-or-later

package main

import (
	"errors"
	"fmt"
	"io"
	"os"
)

func closeFile(file *os.File, result *error) {
	if err := file.Close(); err != nil && !errors.Is(err, os.ErrClosed) {
		*result = errors.Join(*result, quotePathError(err))
	}
}

func removeFile(path string, result *error) {
	if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
		*result = errors.Join(*result, quotePathError(err))
	}
}

// reportWriter keeps the first write failure in a multipart CLI report.
// Callers check err before reporting success.
type reportWriter struct {
	output io.Writer
	err    error
}

func (w *reportWriter) printf(format string, args ...any) {
	if w.err == nil {
		_, w.err = fmt.Fprintf(w.output, format, args...)
	}
}

func (w *reportWriter) println(args ...any) {
	if w.err == nil {
		_, w.err = fmt.Fprintln(w.output, args...)
	}
}

func (w *reportWriter) print(args ...any) {
	if w.err == nil {
		_, w.err = fmt.Fprint(w.output, args...)
	}
}
