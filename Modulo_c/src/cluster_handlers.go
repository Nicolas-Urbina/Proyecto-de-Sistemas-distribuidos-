package main

import (
	"context"
	"encoding/json"
	"net/http"
	"strings"
	"time"

	"go.mongodb.org/mongo-driver/bson"
)

func manejarEstadoCluster(respuesta http.ResponseWriter, peticion *http.Request) {
	if peticion.Method != http.MethodGet {
		http.Error(respuesta, `{"error":"Metodo no permitido"}`, http.StatusMethodNotAllowed)
		return
	}
	if len(clientesMongoEstado) != 2 {
		respuesta.Header().Set("Content-Type", "application/json")
		respuesta.WriteHeader(http.StatusServiceUnavailable)
		_ = json.NewEncoder(respuesta).Encode(map[string]string{
			"error": "El acceso de monitoreo de MongoDB no está configurado",
		})
		return
	}

	conjuntos := make([]map[string]interface{}, 0, len(clientesMongoEstado))
	for indice, cliente := range clientesMongoEstado {
		contexto, cancelar := context.WithTimeout(peticion.Context(), 3*time.Second)
		var estado bson.M
		err := cliente.Database("admin").RunCommand(contexto, bson.D{{Key: "replSetGetStatus", Value: 1}}).Decode(&estado)
		cancelar()
		if err != nil {
			respuesta.Header().Set("Content-Type", "application/json")
			respuesta.WriteHeader(http.StatusServiceUnavailable)
			_ = json.NewEncoder(respuesta).Encode(map[string]string{
				"error": "No se pudo consultar el estado de MongoDB",
			})
			return
		}

		miembros := make([]map[string]interface{}, 0)
		elementos, ok := estado["members"].(bson.A)
		if !ok {
			elementos, ok = estado["members"].([]interface{})
		}
		if ok {
			for _, elemento := range elementos {
				miembro, ok := elemento.(bson.M)
				if !ok {
					continue
				}
				nombre, _ := miembro["name"].(string)
				estadoMiembro, _ := miembro["stateStr"].(string)
				saludable := false
				switch salud := miembro["health"].(type) {
				case float64:
					saludable = salud == 1
				case int32:
					saludable = salud == 1
				case int64:
					saludable = salud == 1
				}
				miembros = append(miembros, map[string]interface{}{
					"name":   strings.Split(nombre, ":")[0],
					"state":  estadoMiembro,
					"health": saludable,
				})
			}
		}

		conjuntos = append(conjuntos, map[string]interface{}{
			"name":    []string{"rs0", "rs1"}[indice],
			"members": miembros,
		})
	}

	respuesta.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(respuesta).Encode(map[string]interface{}{
		"replica_sets": conjuntos,
	})
}
