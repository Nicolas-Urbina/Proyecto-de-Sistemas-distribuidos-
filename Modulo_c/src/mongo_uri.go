package main

import (
	"fmt"
	"os"
	"strings"
)

func cargarMongoURI() (string, error) {
	if ruta := os.Getenv("MONGO_URI_FILE"); ruta != "" {
		contenido, err := os.ReadFile(ruta)
		if err != nil {
			return "", fmt.Errorf("no se pudo leer MONGO_URI_FILE: %w", err)
		}

		uri := strings.TrimSpace(string(contenido))
		if uri == "" {
			return "", fmt.Errorf("MONGO_URI_FILE está vacío")
		}
		return uri, nil
	}

	if uri := strings.TrimSpace(os.Getenv("MONGO_URI")); uri != "" {
		return uri, nil
	}

	return "mongodb://localhost:27017", nil
}
