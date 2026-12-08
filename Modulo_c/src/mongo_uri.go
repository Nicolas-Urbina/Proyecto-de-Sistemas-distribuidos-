package main

import (
	"fmt"
	"os"
	"strings"
)

func cargarMongoURIs() ([]string, error) {
	primaryURI, err := cargarMongoURI("MONGO_URI_FILE")
	if err != nil {
		return nil, err
	}
	if primaryURI == "" {
		primaryURI = strings.TrimSpace(os.Getenv("MONGO_URI"))
		if primaryURI == "" {
			primaryURI = "mongodb://localhost:27017"
		}
	}

	uris := []string{primaryURI}
	secondaryURI, err := cargarMongoURI("MONGO_URI_SECONDARY_FILE")
	if err != nil {
		return nil, err
	}
	if secondaryURI == "" {
		secondaryURI = strings.TrimSpace(os.Getenv("MONGO_URI_SECONDARY"))
	}
	if secondaryURI != "" {
		uris = append(uris, secondaryURI)
	}
	return uris, nil
}

func cargarMongoURIsMonitoreo() ([]string, error) {
	primaria, err := cargarMongoURI("MONGO_STATUS_URI_FILE")
	if err != nil {
		return nil, err
	}
	secundaria, err := cargarMongoURI("MONGO_STATUS_URI_SECONDARY_FILE")
	if err != nil {
		return nil, err
	}
	if primaria == "" || secundaria == "" {
		return nil, fmt.Errorf("se requieren las URI de monitoreo de ambos Replica Sets")
	}
	return []string{primaria, secundaria}, nil
}

func cargarMongoURI(variable string) (string, error) {
	ruta := os.Getenv(variable)
	if ruta == "" {
		return "", nil
	}

	contenido, err := os.ReadFile(ruta)
	if err != nil {
		return "", fmt.Errorf("no se pudo leer %s: %w", variable, err)
	}
	uri := strings.TrimSpace(string(contenido))
	if uri == "" {
		return "", fmt.Errorf("%s está vacío", variable)
	}
	return uri, nil
}
