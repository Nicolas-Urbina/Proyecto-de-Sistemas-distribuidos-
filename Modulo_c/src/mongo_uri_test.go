package main

import (
	"os"
	"path/filepath"
	"testing"
)

func TestCargarMongoURIsPrefiereArchivoYRecortaEspacios(t *testing.T) {
	ruta := filepath.Join(t.TempDir(), "mongo-uri")
	if err := os.WriteFile(ruta, []byte("  mongodb://replica-set \n"), 0600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("MONGO_URI_FILE", ruta)
	t.Setenv("MONGO_URI", "mongodb://fallback")

	uris, err := cargarMongoURIs()
	if err != nil {
		t.Fatal(err)
	}
	if len(uris) != 1 || uris[0] != "mongodb://replica-set" {
		t.Fatalf("URIs inesperadas: %#v", uris)
	}
}

func TestCargarMongoURIsRechazaArchivoVacio(t *testing.T) {
	ruta := filepath.Join(t.TempDir(), "mongo-uri")
	if err := os.WriteFile(ruta, []byte(" \n"), 0600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("MONGO_URI_FILE", ruta)

	if _, err := cargarMongoURIs(); err == nil {
		t.Fatal("se esperaba un error para un archivo URI vacío")
	}
}

func TestCargarMongoURISigueAdmitiendoVariableExistente(t *testing.T) {
	t.Setenv("MONGO_URI_FILE", "")
	t.Setenv("MONGO_URI", "mongodb://legacy")

	uris, err := cargarMongoURIs()
	if err != nil {
		t.Fatal(err)
	}
	if len(uris) != 1 || uris[0] != "mongodb://legacy" {
		t.Fatalf("URIs inesperadas: %#v", uris)
	}
}

func TestCargarMongoURIsCargaLosDosShards(t *testing.T) {
	primary := filepath.Join(t.TempDir(), "mongo-uri-rs0")
	secondary := filepath.Join(t.TempDir(), "mongo-uri-rs1")
	if err := os.WriteFile(primary, []byte(" mongodb://rs0 \n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(secondary, []byte(" mongodb://rs1 \n"), 0600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("MONGO_URI_FILE", primary)
	t.Setenv("MONGO_URI_SECONDARY_FILE", secondary)

	uris, err := cargarMongoURIs()
	if err != nil {
		t.Fatal(err)
	}
	if len(uris) != 2 || uris[0] != "mongodb://rs0" || uris[1] != "mongodb://rs1" {
		t.Fatalf("URIs inesperadas: %#v", uris)
	}
}

func TestCargarMongoURIsMonitoreoRequiereLosDosReplicaSets(t *testing.T) {
	primaria := filepath.Join(t.TempDir(), "mongo-status-rs0")
	secundaria := filepath.Join(t.TempDir(), "mongo-status-rs1")
	if err := os.WriteFile(primaria, []byte(" mongodb://monitor-rs0 \n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(secundaria, []byte(" mongodb://monitor-rs1 \n"), 0600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("MONGO_STATUS_URI_FILE", primaria)
	t.Setenv("MONGO_STATUS_URI_SECONDARY_FILE", secundaria)

	uris, err := cargarMongoURIsMonitoreo()
	if err != nil {
		t.Fatal(err)
	}
	if len(uris) != 2 || uris[0] != "mongodb://monitor-rs0" || uris[1] != "mongodb://monitor-rs1" {
		t.Fatalf("URIs inesperadas: %#v", uris)
	}
}

func TestCargarMongoURIsMonitoreoRechazaConfiguracionIncompleta(t *testing.T) {
	ruta := filepath.Join(t.TempDir(), "mongo-status-rs0")
	if err := os.WriteFile(ruta, []byte("mongodb://monitor-rs0"), 0600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("MONGO_STATUS_URI_FILE", ruta)
	t.Setenv("MONGO_STATUS_URI_SECONDARY_FILE", "")

	if _, err := cargarMongoURIsMonitoreo(); err == nil {
		t.Fatal("se esperaba un error cuando falta la URI del segundo Replica Set")
	}
}
