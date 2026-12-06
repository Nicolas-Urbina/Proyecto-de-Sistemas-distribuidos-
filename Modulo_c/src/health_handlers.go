package main

import (
	"context"
	"encoding/json"
	"net/http"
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
	if clienteMongo == nil {
		http.Error(respuesta, `{"error":"MongoDB no disponible"}`, http.StatusServiceUnavailable)
		return
	}
	contexto, cancelar := context.WithTimeout(peticion.Context(), 2*time.Second)
	defer cancelar()
	if err := clienteMongo.Ping(contexto, nil); err != nil {
		http.Error(respuesta, `{"error":"MongoDB no disponible"}`, http.StatusServiceUnavailable)
		return
	}
	respuesta.WriteHeader(http.StatusOK)
	respuesta.Write([]byte(`{"mensaje": "El servidor Modulo C (Go) esta activo", "estado": "exitoso"}`))
}
