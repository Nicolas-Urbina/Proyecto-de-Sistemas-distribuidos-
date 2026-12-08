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

	urisMongoEstado, errorURIEstado := cargarMongoURIsMonitoreo()
	if errorURIEstado != nil {
		fmt.Println("[ADVERTENCIA] No se pudo cargar la configuración de monitoreo de MongoDB:", errorURIEstado)
	} else if errorConexionEstado := conectarMongoEstado(urisMongoEstado); errorConexionEstado != nil {
		fmt.Println("[ADVERTENCIA] No se pudo inicializar el acceso de monitoreo de MongoDB:", errorConexionEstado)
	}

	// Rutas de estado y salud (compatibles con el formato de Módulo B y Módulo A)
	http.HandleFunc("/", manejarRaiz)
	http.HandleFunc("/health", manejarEstadoServidor)
	http.HandleFunc("/api/iniciacion", manejarEstadoServidor)
	http.HandleFunc("/cluster", manejarEstadoCluster)

	// Rutas de auditoría (soporta tanto /auditoria requerida por Módulo A como /api/auditoria)
	http.HandleFunc("/auditoria", manejarAuditoria)
	http.HandleFunc("/auditoria/", manejarAuditoria)
	http.HandleFunc("/api/auditoria", manejarAuditoria)

	direccion := ":" + puerto
	fmt.Printf("[INICIO] Servidor Módulo C (Auditoría) activo y escuchando en el puerto %s (http://0.0.0.0:%s)\n", puerto, puerto)
	manejador := http.HandlerFunc(func(respuesta http.ResponseWriter, peticion *http.Request) {
		identificadorInstancia, errorHostname := os.Hostname()
		if errorHostname != nil {
			http.Error(respuesta, `{"error":"No se pudo obtener el identificador de instancia"}`, http.StatusInternalServerError)
			return
		}
		respuesta.Header().Set("X-Instance-ID", identificadorInstancia)
		http.DefaultServeMux.ServeHTTP(respuesta, peticion)
	})
	errorServidor := http.ListenAndServe(direccion, manejador)
	if errorServidor != nil {
		fmt.Println("[ERROR] Error al arrancar el servidor:", errorServidor)
	}
}
