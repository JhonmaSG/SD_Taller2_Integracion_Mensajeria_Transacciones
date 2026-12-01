package usecase

import (
	"context"
	"testing"
	"time"

	"github.com/JhonmaSG/SD_Taller1_Coordinacion_y_datos_del_sistema/src/bully-algorithm/internal/domain/model"
)

func TestProbeHigherPriorityStepsDownWhenHigherNodeAnswers(t *testing.T) {
	transport := &electionTransportFake{}
	membership := electionMembershipFake{local: model.Node{ID: 1}, peers: []model.Node{{ID: 2}, {ID: 3}}}
	uc, err := NewBullyElectionUseCaseWithTimeout(membership, transport, 20*time.Millisecond)
	if err != nil {
		t.Fatal(err)
	}

	// Nadie responde: el nodo 1 queda como coordinador aislado.
	if _, err := uc.Start(context.Background()); err != nil {
		t.Fatal(err)
	}
	if !uc.IsLocalCoordinator() {
		t.Fatal("isolated node should proclaim itself coordinator")
	}

	// Al reconectarse, el nodo 3 responde. El nodo 1 debe ceder.
	transport.election = map[model.NodeID]bool{3: true}
	acked, err := uc.ProbeHigherPriority(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if !acked {
		t.Fatal("probe should report that a higher node answered")
	}
	if uc.IsLocalCoordinator() {
		t.Fatal("node 1 must stop being coordinator when node 3 answers")
	}
}

func TestProbeHigherPriorityKeepsCoordinatorWhenNobodyAnswers(t *testing.T) {
	transport := &electionTransportFake{}
	membership := electionMembershipFake{local: model.Node{ID: 1}, peers: []model.Node{{ID: 2}, {ID: 3}}}
	uc, err := NewBullyElectionUseCaseWithTimeout(membership, transport, time.Millisecond)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := uc.Start(context.Background()); err != nil {
		t.Fatal(err)
	}

	acked, err := uc.ProbeHigherPriority(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if acked || !uc.IsLocalCoordinator() {
		t.Fatalf("acked=%v coordinator=%v, want no step-down", acked, uc.IsLocalCoordinator())
	}
}
