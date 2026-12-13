package maintest

import "os"

func MkTempDir() string {
	dir, err := os.MkdirTemp("", "sqlite3-test-*")
	if err != nil {
		panic(err)
	}
	return dir
}

func RemoveAll(path string) {
	if err := os.RemoveAll(path); err != nil {
		panic(err)
	}
}
