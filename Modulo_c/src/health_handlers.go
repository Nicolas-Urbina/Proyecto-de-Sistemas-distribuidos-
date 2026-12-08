package main

import (
	"context"
	"encoding/json"
	"net/http"
	"os"
	"time"
)

// manejarRaiz responde en GET / con el formato estandarizado del proyecto.
func manejarRaiz(respuesta http.ResponseWriter, peticion *http.Request) {
	if peticion.URL.Path != "/" {
		http.NotFound(respuesta, peticion)
		return
	}
	respuesta.Header().Set("Content-Type", "application/json")
	respuesta.Header().Set("Access-Control-Allow-Origin", "*")
	json.NewEncoder(respuesta).Encode(RespuestaEstado{
		Servicio: "Auditoría",
		Modulo:   "C",
		Estado:   "Online",
	})
}

// manejarEstadoServidor endpoint adicional de health check.
func manejarEstadoServidor(respuesta http.ResponseWriter, peticion *http.Request) {
	respuesta.Header().Set("Content-Type", "application/json")
	respuesta.Header().Set("Access-Control-Allow-Origin", "*")
	identificadorInstancia, errorHostname := os.Hostname()
	if errorHostname != nil {
		http.Error(respuesta, `{"error":"No se pudo obtener el identificador de instancia"}`, http.StatusInternalServerError)
		return
	}
	if len(clientesMongo) == 0 {
		respuesta.WriteHeader(http.StatusServiceUnavailable)
		json.NewEncoder(respuesta).Encode(map[string]string{
			"estado":      "degradado",
			"instance_id": identificadorInstancia,
		})
		return
	}
	contexto, cancelar := context.WithTimeout(peticion.Context(), 2*time.Second)
	defer cancelar()
	for _, cliente := range clientesMongo {
		if err := cliente.Ping(contexto, nil); err != nil {
			respuesta.WriteHeader(http.StatusServiceUnavailable)
			json.NewEncoder(respuesta).Encode(map[string]string{
				"estado":      "degradado",
				"instance_id": identificadorInstancia,
			})
			return
		}
	}
	json.NewEncoder(respuesta).Encode(map[string]string{
		"estado":      "ok",
		"instance_id": identificadorInstancia,
	})
}
