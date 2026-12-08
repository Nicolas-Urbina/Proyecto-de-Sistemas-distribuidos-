package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"time"

	"go.mongodb.org/mongo-driver/bson"
	"go.mongodb.org/mongo-driver/bson/primitive"
)

// manejarAuditoria procesa el registro y la consulta de eventos de auditoría.
func manejarAuditoria(respuesta http.ResponseWriter, peticion *http.Request) {
	respuesta.Header().Set("Content-Type", "application/json")
	respuesta.Header().Set("Access-Control-Allow-Origin", "*")
	respuesta.Header().Set("Access-Control-Allow-Methods", "POST, GET, DELETE, OPTIONS")
	respuesta.Header().Set("Access-Control-Allow-Headers", "Content-Type")

	if peticion.Method == http.MethodOptions {
		respuesta.WriteHeader(http.StatusOK)
		return
	}

	switch peticion.Method {
	case http.MethodPost:
		var entrada PeticionAuditoria
		errorDecodificar := json.NewDecoder(peticion.Body).Decode(&entrada)
		if errorDecodificar != nil {
			respuesta.WriteHeader(http.StatusBadRequest)
			respuesta.Write([]byte(`{"error": "El payload enviado no es un JSON valido"}`))
			return
		}

		if entrada.TransaccionID == "" {
			entrada.TransaccionID = fmt.Sprintf("tx-%d", time.Now().UnixNano())
		}
		if entrada.PayloadHash == "" {
			textoParaHash := fmt.Sprintf("%.2f-%s-%s-%s", entrada.Monto, entrada.Moneda, entrada.CuentaOrigen, entrada.CuentaDestino)
			hash := sha256.Sum256([]byte(textoParaHash))
			entrada.PayloadHash = hex.EncodeToString(hash[:])
		}
		if entrada.Evento == "" {
			entrada.Evento = "TRANSACCION_REGISTRADA"
		}

		ahora := time.Now().UTC()
		nuevaID := primitive.NewObjectID()

		nuevaTraza := RegistroAuditoria{
			ID:            nuevaID,
			Monto:         entrada.Monto,
			Moneda:        entrada.Moneda,
			CuentaOrigen:  entrada.CuentaOrigen,
			CuentaDestino: entrada.CuentaDestino,
			Descripcion:   entrada.Descripcion,
			TransaccionID: entrada.TransaccionID,
			Evento:        entrada.Evento,
			OrigenIP:      entrada.OrigenIP,
			PayloadHash:   entrada.PayloadHash,
			FechaRegistro: ahora,
		}

		idString := nuevaID.Hex()

		coleccion := coleccionParaTransaccion(entrada.TransaccionID)
		if coleccion == nil {
			respuesta.WriteHeader(http.StatusServiceUnavailable)
			respuesta.Write([]byte(`{"error": "MongoDB no disponible", "mensaje": "La auditoría no se registró."}`))
			return
		}

		contextoGuardado, cancelarGuardado := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancelarGuardado()
		if _, errorInsertar := coleccion.InsertOne(contextoGuardado, nuevaTraza); errorInsertar != nil {
			fmt.Println("[ERROR] No se pudo guardar la auditoria en MongoDB:", errorInsertar)
			respuesta.WriteHeader(http.StatusServiceUnavailable)
			respuesta.Write([]byte(`{"error": "MongoDB no disponible", "mensaje": "La auditoría no se registró."}`))
			return
		}
		fmt.Printf("[OK] Auditoria registrada en MongoDB | ID: %s | TransaccionID: %s\n", idString, entrada.TransaccionID)

		// Responder al Módulo A exactamente con la estructura esperada.
		respuesta.WriteHeader(http.StatusCreated)
		json.NewEncoder(respuesta).Encode(RespuestaAuditoria{
			AuditoriaID: idString,
			Estado:      "REGISTRADO",
			Timestamp:   ahora.Format(time.RFC3339),
		})

	case http.MethodGet:
		listaDeTrazas := make([]RegistroAuditoria, 0)

		if len(coleccionesAuditoria) == 0 {
			respuesta.WriteHeader(http.StatusServiceUnavailable)
			respuesta.Write([]byte(`{"error": "MongoDB no disponible"}`))
			return
		}

		contextoConsulta, cancelarConsulta := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancelarConsulta()
		for _, coleccion := range coleccionesAuditoria {
			cursor, errorConsulta := coleccion.Find(contextoConsulta, bson.M{})
			if errorConsulta != nil {
				respuesta.WriteHeader(http.StatusServiceUnavailable)
				respuesta.Write([]byte(`{"error": "No se pudo consultar MongoDB"}`))
				return
			}
			defer cursor.Close(contextoConsulta)
			for cursor.Next(contextoConsulta) {
				var traza RegistroAuditoria
				if err := cursor.Decode(&traza); err != nil {
					respuesta.WriteHeader(http.StatusInternalServerError)
					respuesta.Write([]byte(`{"error": "No se pudo leer una auditoría"}`))
					return
				}
				listaDeTrazas = append(listaDeTrazas, traza)
			}
			if errorCursor := cursor.Err(); errorCursor != nil {
				respuesta.WriteHeader(http.StatusServiceUnavailable)
				respuesta.Write([]byte(`{"error": "No se pudo completar la consulta en MongoDB"}`))
				return
			}
		}

		respuesta.WriteHeader(http.StatusOK)
		json.NewEncoder(respuesta).Encode(listaDeTrazas)

	case http.MethodDelete:
		transaccionID := peticion.URL.Query().Get("transaccion_id")
		if transaccionID == "" {
			respuesta.WriteHeader(http.StatusBadRequest)
			respuesta.Write([]byte(`{"error": "El parámetro transaccion_id es obligatorio"}`))
			return
		}
		coleccion := coleccionParaTransaccion(transaccionID)
		if coleccion == nil {
			respuesta.WriteHeader(http.StatusServiceUnavailable)
			respuesta.Write([]byte(`{"error": "MongoDB no disponible"}`))
			return
		}

		contextoEliminacion, cancelarEliminacion := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancelarEliminacion()
		resultado, errorEliminacion := coleccion.DeleteMany(
			contextoEliminacion,
			bson.M{"transaccion_id": transaccionID},
		)
		if errorEliminacion != nil {
			respuesta.WriteHeader(http.StatusServiceUnavailable)
			respuesta.Write([]byte(`{"error": "No se pudo eliminar la auditoría en MongoDB"}`))
			return
		}

		respuesta.WriteHeader(http.StatusOK)
		json.NewEncoder(respuesta).Encode(map[string]interface{}{
			"transaccion_id":        transaccionID,
			"auditorias_eliminadas": resultado.DeletedCount,
		})

	default:
		respuesta.WriteHeader(http.StatusMethodNotAllowed)
		respuesta.Write([]byte(`{"error": "Metodo no permitido, use POST, GET o DELETE"}`))
	}
}
