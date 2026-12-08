package main

import (
	"fmt"
	"net/http"
	"os"
)

func main() {
	puerto := os.Getenv("PORT")
	if puerto == "" {
		puerto = "6001"
	}

	urisMongo, errorURI := cargarMongoURIs()
	if errorURI != nil {
		fmt.Println("[ERROR] No se pudo cargar la configuración de MongoDB:", errorURI)
		os.Exit(1)
	}

	nombreDB := os.Getenv("MONGO_DB")
	if nombreDB == "" {
		nombreDB = "auditoria_db"
	}

	if errorConexion := conectarMongo(urisMongo, nombreDB); errorConexion != nil {
		fmt.Println("[ERROR] No se pudo inicializar MongoDB:", errorConexion)
		os.Exit(1)
	}

	// Rutas de estado y salud (compatibles con el formato de Módulo B y Módulo A)
	http.HandleFunc("/", manejarRaiz)
	http.HandleFunc("/health", manejarEstadoServidor)
	http.HandleFunc("/api/iniciacion", manejarEstadoServidor)

	// Rutas de auditoría (soporta tanto /auditoria requerida por Módulo A como /api/auditoria)
	http.HandleFunc("/auditoria", manejarAuditoria)
	http.HandleFunc("/auditoria/", manejarAuditoria)
	http.HandleFunc("/api/auditoria", manejarAuditoria)

	direccion := ":" + puerto
	fmt.Printf("[INICIO] Servidor Módulo C (Auditoría) activo y escuchando en el puerto %s (http://0.0.0.0:%s)\n", puerto, puerto)
	errorServidor := http.ListenAndServe(direccion, nil)
	if errorServidor != nil {
		fmt.Println("[ERROR] Error al arrancar el servidor:", errorServidor)
	}
}
