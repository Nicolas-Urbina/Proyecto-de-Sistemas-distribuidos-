package main

import "testing"

func TestIndiceParticionAuditoriaDistribuyeDeterministicamente(t *testing.T) {
	particiones := map[int]bool{}
	for i := 0; i < 100; i++ {
		id := "tx-" + string(rune('a'+i%26)) + "-" + string(rune('0'+i/26))
		particion := indiceParticionAuditoria(id, 2)
		if particion < 0 || particion > 1 {
			t.Fatalf("índice de partición fuera de rango: %d", particion)
		}
		particiones[particion] = true
		if again := indiceParticionAuditoria(id, 2); again != particion {
			t.Fatalf("el id %q cambió de partición: %d != %d", id, particion, again)
		}
	}
	if len(particiones) != 2 {
		t.Fatalf("se esperaba distribución en ambos shards, se obtuvo %#v", particiones)
	}
}

func TestIndiceParticionAuditoriaManejaCantidadNoPositiva(t *testing.T) {
	if indiceParticionAuditoria("tx-1", 0) != -1 {
		t.Fatal("una cantidad de particiones vacía debe devolver -1")
	}
	if indiceParticionAuditoria("tx-1", 1) != 0 {
		t.Fatal("una partición única debe usar el índice 0")
	}
}
