package main

import (
	"os"
	"path/filepath"
	"testing"
)

func TestCargarMongoURIPrefiereArchivoYRecortaEspacios(t *testing.T) {
	ruta := filepath.Join(t.TempDir(), "mongo-uri")
	if err := os.WriteFile(ruta, []byte("  mongodb://replica-set \n"), 0600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("MONGO_URI_FILE", ruta)
	t.Setenv("MONGO_URI", "mongodb://fallback")

	uri, err := cargarMongoURI()
	if err != nil {
		t.Fatal(err)
	}
	if uri != "mongodb://replica-set" {
		t.Fatalf("URI inesperada: %q", uri)
	}
}

func TestCargarMongoURIRechazaArchivoVacio(t *testing.T) {
	ruta := filepath.Join(t.TempDir(), "mongo-uri")
	if err := os.WriteFile(ruta, []byte(" \n"), 0600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("MONGO_URI_FILE", ruta)

	if _, err := cargarMongoURI(); err == nil {
		t.Fatal("se esperaba un error para un archivo URI vacío")
	}
}

func TestCargarMongoURISigueAdmitiendoVariableExistente(t *testing.T) {
	t.Setenv("MONGO_URI_FILE", "")
	t.Setenv("MONGO_URI", "mongodb://legacy")

	uri, err := cargarMongoURI()
	if err != nil {
		t.Fatal(err)
	}
	if uri != "mongodb://legacy" {
		t.Fatalf("URI inesperada: %q", uri)
	}
}
