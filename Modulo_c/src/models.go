package main

import (
	"time"

	"go.mongodb.org/mongo-driver/bson/primitive"
)

type PeticionAuditoria struct {
	Monto         float64 `json:"monto,omitempty"`
	Moneda        string  `json:"moneda,omitempty"`
	CuentaOrigen  string  `json:"cuenta_origen,omitempty"`
	CuentaDestino string  `json:"cuenta_destino,omitempty"`
	Descripcion   string  `json:"descripcion,omitempty"`
	TransaccionID string  `json:"transaccion_id"`
	Evento        string  `json:"evento"`
	OrigenIP      string  `json:"origen_ip"`
	PayloadHash   string  `json:"payload_hash"`
}

type RegistroAuditoria struct {
	ID            primitive.ObjectID `json:"id,omitempty" bson:"_id,omitempty"`
	Monto         float64            `json:"monto,omitempty" bson:"monto,omitempty"`
	Moneda        string             `json:"moneda,omitempty" bson:"moneda,omitempty"`
	CuentaOrigen  string             `json:"cuenta_origen,omitempty" bson:"cuenta_origen,omitempty"`
	CuentaDestino string             `json:"cuenta_destino,omitempty" bson:"cuenta_destino,omitempty"`
	Descripcion   string             `json:"descripcion,omitempty" bson:"descripcion,omitempty"`
	TransaccionID string             `json:"transaccion_id" bson:"transaccion_id"`
	Evento        string             `json:"evento" bson:"evento"`
	OrigenIP      string             `json:"origen_ip" bson:"origen_ip"`
	PayloadHash   string             `json:"payload_hash" bson:"payload_hash"`
	FechaRegistro time.Time          `json:"fecha_registro" bson:"fecha_registro"`
}

type RespuestaAuditoria struct {
	AuditoriaID string `json:"auditoria_id"`
	Estado      string `json:"estado"`
	Timestamp   string `json:"timestamp"`
}

type RespuestaEstado struct {
	Servicio string `json:"Servicio"`
	Modulo   string `json:"Módulo"`
	Estado   string `json:"Estado"`
}
