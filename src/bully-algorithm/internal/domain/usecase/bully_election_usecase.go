package usecase

import (
	"context"
	"errors"
	"fmt"
	"sync"
	"time"

	"github.com/JhonmaSG/SD_Taller1_Coordinacion_y_datos_del_sistema/src/bully-algorithm/internal/domain/model"
	"github.com/JhonmaSG/SD_Taller1_Coordinacion_y_datos_del_sistema/src/bully-algorithm/internal/ports"
)

// RoleEvent se emite cuando el nodo local entra o sale del rol de coordinador.
// PreviousLeader es el último coordinador observado distinto del nodo local
// antes de este cambio, o 0 si no se conoce.
type RoleEvent struct {
	IsCoordinator  bool
	PreviousLeader model.NodeID
}

// BullyElectionUseCase implementa una ronda del algoritmo del Matón.
//
// El caso de uso solo conoce puertos. Un adaptador gRPC puede transportar
// ELECTION, OK y COORDINATOR sin introducir dependencias de gRPC en el dominio.
type BullyElectionUseCase struct {
	membership ports.MembershipPort
	transport  ports.ElectionTransportPort

	// electionTimeout limita cada ronda iniciada por el nodo, incluidas las
	// rondas disparadas al recibir ELECTION. Un peer caído nunca debe dejar una
	// goroutine de elección esperando indefinidamente.
	electionTimeout time.Duration

	mu          sync.RWMutex
	inProgress  bool
	lastResult  model.ElectionResult
	coordinator *model.Node

	roleObserver        func(RoleEvent)
	reportedCoordinator bool
	observedLeader      model.NodeID
}

// NewBullyElectionUseCase construye el caso de uso con un timeout seguro para
// las elecciones disparadas por mensajes entrantes.
func NewBullyElectionUseCase(
	membership ports.MembershipPort,
	transport ports.ElectionTransportPort,
) (*BullyElectionUseCase, error) {
	return NewBullyElectionUseCaseWithTimeout(membership, transport, 3*time.Second)
}

// NewBullyElectionUseCaseWithTimeout permite que la infraestructura inyecte el
// timeout configurado para el nodo sin acoplar el dominio a variables de
// entorno o archivos de configuración.
func NewBullyElectionUseCaseWithTimeout(
	membership ports.MembershipPort,
	transport ports.ElectionTransportPort,
	electionTimeout time.Duration,
) (*BullyElectionUseCase, error) {
	if membership == nil {
		return nil, errors.New("membership port must not be nil")
	}
	if transport == nil {
		return nil, errors.New("election transport port must not be nil")
	}
	if electionTimeout <= 0 {
		return nil, errors.New("election timeout must be greater than zero")
	}

	return &BullyElectionUseCase{
		membership:      membership,
		transport:       transport,
		electionTimeout: electionTimeout,
		lastResult:      model.ElectionResult{State: model.ElectionIdle},
	}, nil
}

// SetRoleObserver registra la función que recibe los cambios de rol del nodo
// local. Debe llamarse antes de iniciar la primera elección. La función se
// ejecuta sin el mutex tomado, pero de forma síncrona: no debe bloquear.
func (uc *BullyElectionUseCase) SetRoleObserver(observer func(RoleEvent)) {
	uc.mu.Lock()
	defer uc.mu.Unlock()
	uc.roleObserver = observer
}

// Start inicia una elección local.
//
// Solo se consulta a nodos con un ID mayor. Si alguno responde, el nodo local
// queda esperando un mensaje COORDINATOR. Si ninguno responde, el nodo local se
// proclama coordinador y anuncia el resultado a toda la membresía conocida.
func (uc *BullyElectionUseCase) Start(ctx context.Context) (model.ElectionResult, error) {
	if ctx == nil {
		return model.ElectionResult{}, errors.New("context must not be nil")
	}

	local, peers, err := uc.membershipSnapshot()
	if err != nil {
		return model.ElectionResult{}, err
	}

	uc.mu.Lock()
	if uc.inProgress {
		result := uc.lastResult.Clone()
		uc.mu.Unlock()
		return result, nil
	}
	uc.inProgress = true
	// Si el nodo local no tiene ningún peer superior en la membresía (es el nodo
	// con mayor ID, como el nodo 3), no borramos el coordinador para evitar
	// rechazar escrituras y heartbeats legítimos durante la fase de anuncio.
	if countHigherPriority(local, peers) == 0 {
		uc.coordinator = &local
		uc.lastResult = model.ElectionResult{
			State:       model.ElectionCoordinator,
			Coordinator: &local,
		}
	} else {
		uc.coordinator = nil
		uc.lastResult = model.ElectionResult{
			State:               model.ElectionInProgress,
			HigherPriorityNodes: countHigherPriority(local, peers),
		}
	}
	uc.mu.Unlock()

	higherPriority := filterHigherPriority(local, peers)
	acknowledged := uc.requestElection(ctx, local, higherPriority)

	// El vencimiento del contexto es el resultado esperado cuando uno o más
	// peers no responden. Esos peers se consideran caídos y no deben impedir que
	// el nodo local se proclame coordinador. Solo una cancelación explícita del
	// contexto aborta la elección.
	if err := ctx.Err(); err != nil && !errors.Is(err, context.DeadlineExceeded) {
		uc.finishWithState(model.ElectionIdle, nil)
		return model.ElectionResult{}, err
	}

	if acknowledged > 0 {
		result := model.ElectionResult{
			State:                  model.ElectionWaitingForCoordinator,
			HigherPriorityNodes:    len(higherPriority),
			AcknowledgedCandidates: acknowledged,
		}
		uc.mu.Lock()
		uc.inProgress = false
		uc.lastResult = result
		uc.mu.Unlock()

		go func() {
			time.Sleep(uc.electionTimeout)
			uc.mu.RLock()
			stillWaiting := uc.lastResult.State == model.ElectionWaitingForCoordinator && uc.coordinator == nil
			uc.mu.RUnlock()
			if stillWaiting {
				electionCtx, cancel := context.WithTimeout(context.Background(), uc.electionTimeout)
				defer cancel()
				_, _ = uc.Start(electionCtx)
			}
		}()

		return result.Clone(), nil
	}

	// No hubo respuesta de un nodo superior. El nodo local gana esta ronda.
	uc.mu.Lock()
	uc.inProgress = false
	uc.coordinator = &local
	uc.lastResult = model.ElectionResult{
		State:               model.ElectionCoordinator,
		Coordinator:         &local,
		HigherPriorityNodes: len(higherPriority),
	}
	uc.mu.Unlock()
	uc.syncRole()

	// La fase de anuncios tiene su propio timeout. Si la consulta a los peers
	// superiores consumió todo el timeout de la elección, reutilizar ctx aquí
	// provocaría que todos los COORDINATOR fallaran inmediatamente aunque el
	// peer esté disponible.
	announcementContext, cancelAnnouncement := context.WithTimeout(
		context.Background(),
		uc.electionTimeout,
	)
	defer cancelAnnouncement()

	failures := uc.announceCoordinator(announcementContext, local, peers)
	uc.mu.Lock()
	uc.lastResult.AnnouncementFailures = failures
	result := uc.lastResult.Clone()
	uc.mu.Unlock()

	return result, nil
}

// HandleCoordinator procesa un mensaje COORDINATOR recibido por el adaptador de
// entrada. La validación de pertenencia evita aceptar un coordinador ajeno a la
// membresía conocida.
func (uc *BullyElectionUseCase) HandleCoordinator(coordinator model.Node) (model.ElectionResult, error) {
	if err := coordinator.Validate(); err != nil {
		return model.ElectionResult{}, err
	}

	local, peers, err := uc.membershipSnapshot()
	if err != nil {
		return model.ElectionResult{}, err
	}
	if !isKnownNode(coordinator, local, peers) {
		return model.ElectionResult{}, fmt.Errorf("coordinator %d is not part of the membership", coordinator.ID)
	}

	state := model.ElectionFollowing
	if coordinator.SameIdentity(local) {
		state = model.ElectionCoordinator
	}

	uc.mu.Lock()
	uc.inProgress = false
	uc.coordinator = &coordinator
	uc.lastResult = model.ElectionResult{
		State:       state,
		Coordinator: &coordinator,
	}
	result := uc.lastResult.Clone()
	uc.mu.Unlock()
	uc.syncRole()

	return result, nil
}

// HandleElection procesa un mensaje ELECTION recibido por el adaptador de
// entrada. Un nodo de mayor prioridad confirma el mensaje y comienza su propia
// elección de forma independiente.
func (uc *BullyElectionUseCase) HandleElection(ctx context.Context, candidate model.Node) (bool, error) {
	if ctx == nil {
		return false, errors.New("context must not be nil")
	}
	if err := candidate.Validate(); err != nil {
		return false, err
	}

	local, peers, err := uc.membershipSnapshot()
	if err != nil {
		return false, err
	}
	if !isKnownNode(candidate, local, peers) {
		return false, fmt.Errorf("election candidate %d is not part of the membership", candidate.ID)
	}
	if !local.HasHigherPriorityThan(candidate) {
		return false, nil
	}

	uc.mu.RLock()
	isCoord := uc.lastResult.State == model.ElectionCoordinator &&
		uc.lastResult.Coordinator != nil && uc.lastResult.Coordinator.SameIdentity(local)
	uc.mu.RUnlock()

	if isCoord {
		// El nodo local ya es el coordinador activo. Confirmamos inmediatamente
		// nuestra autoridad enviándole un anuncio al candidato sin reiniciar el
		// estado en memoria ni interrumpir heartbeats o escrituras.
		go func() {
			announceCtx, cancel := context.WithTimeout(context.Background(), uc.electionTimeout)
			defer cancel()
			_ = uc.transport.AnnounceCoordinator(announceCtx, local, candidate, local)
		}()
		return true, nil
	}

	go func() {
		electionContext, cancel := context.WithTimeout(context.Background(), uc.electionTimeout)
		defer cancel()
		_, _ = uc.Start(electionContext)
	}()

	return true, nil
}

// ProbeHigherPriority consulta a los nodos de mayor prioridad cuando el nodo
// local es coordinador. Si alguno responde, el nodo local cede y vuelve a
// ejecutar Bully, de modo que el nodo superior termine anunciándose como
// coordinador. Un coordinador que quedó aislado usa esta comprobación al
// reconectarse para no seguir compitiendo con el coordinador real.
func (uc *BullyElectionUseCase) ProbeHigherPriority(ctx context.Context) (bool, error) {
	if ctx == nil {
		return false, errors.New("context must not be nil")
	}
	if !uc.IsLocalCoordinator() {
		return false, nil
	}

	local, peers, err := uc.membershipSnapshot()
	if err != nil {
		return false, err
	}
	higherPriority := filterHigherPriority(local, peers)
	if len(higherPriority) == 0 {
		return false, nil
	}
	if uc.requestElection(ctx, local, higherPriority) == 0 {
		return false, nil
	}

	// Start usa su propio contexto. Reutilizar el de la comprobación podría
	// expirar durante la nueva ronda y proclamar de nuevo al nodo local.
	electionContext, cancel := context.WithTimeout(context.Background(), uc.electionTimeout)
	defer cancel()
	if _, err := uc.Start(electionContext); err != nil {
		return true, err
	}
	return true, nil
}

// CurrentCoordinator devuelve el coordinador observado actualmente.
func (uc *BullyElectionUseCase) CurrentCoordinator() (model.Node, bool) {
	uc.mu.RLock()
	defer uc.mu.RUnlock()

	if uc.coordinator == nil {
		return model.Node{}, false
	}

	return *uc.coordinator, true
}

// IsLocalCoordinator indica si el nodo local puede aceptar escrituras.
func (uc *BullyElectionUseCase) IsLocalCoordinator() bool {
	local := uc.membership.LocalNode()
	result := uc.CurrentResult()
	return result.State == model.ElectionCoordinator &&
		result.Coordinator != nil && result.Coordinator.SameIdentity(local)
}

// CurrentResult permite consultar el último estado sin modificarlo.
func (uc *BullyElectionUseCase) CurrentResult() model.ElectionResult {
	uc.mu.RLock()
	defer uc.mu.RUnlock()

	return uc.lastResult.Clone()
}

// syncRole compara el rol actual con el último reportado. Si cambió, notifica
// al observador. Debe llamarse sin el mutex tomado.
func (uc *BullyElectionUseCase) syncRole() {
	local := uc.membership.LocalNode()

	uc.mu.Lock()
	isCoordinator := uc.lastResult.State == model.ElectionCoordinator &&
		uc.lastResult.Coordinator != nil && uc.lastResult.Coordinator.SameIdentity(local)
	previousLeader := uc.observedLeader
	if uc.lastResult.Coordinator != nil {
		uc.observedLeader = uc.lastResult.Coordinator.ID
	}
	if isCoordinator == uc.reportedCoordinator {
		uc.mu.Unlock()
		return
	}
	uc.reportedCoordinator = isCoordinator
	observer := uc.roleObserver
	uc.mu.Unlock()

	if observer == nil {
		return
	}
	if previousLeader == local.ID {
		previousLeader = 0
	}
	observer(RoleEvent{IsCoordinator: isCoordinator, PreviousLeader: previousLeader})
}

type electionResponse struct {
	acknowledged bool
}

func (uc *BullyElectionUseCase) requestElection(
	ctx context.Context,
	local model.Node,
	candidates []model.Node,
) int {
	if len(candidates) == 0 {
		return 0
	}

	responses := make(chan electionResponse, len(candidates))
	for _, candidate := range candidates {
		go func(candidate model.Node) {
			acknowledged, _ := uc.transport.RequestElection(ctx, local, candidate)
			responses <- electionResponse{acknowledged: acknowledged}
		}(candidate)
	}

	acknowledged := 0
	for range candidates {
		select {
		case response := <-responses:
			if response.acknowledged {
				acknowledged++
			}
		case <-ctx.Done():
			return acknowledged
		}
	}

	return acknowledged
}

func (uc *BullyElectionUseCase) announceCoordinator(
	ctx context.Context,
	local model.Node,
	peers []model.Node,
) []model.NodeID {
	if len(peers) == 0 {
		return nil
	}

	type announcementResult struct {
		id      model.NodeID
		failure bool
	}
	results := make(chan announcementResult, len(peers))
	for _, peer := range peers {
		go func(peer model.Node) {
			err := uc.transport.AnnounceCoordinator(ctx, local, peer, local)
			results <- announcementResult{id: peer.ID, failure: err != nil}
		}(peer)
	}

	failed := make(map[model.NodeID]bool)
	completed := make(map[model.NodeID]bool)
	for range peers {
		select {
		case result := <-results:
			completed[result.id] = true
			if result.failure {
				failed[result.id] = true
			}
		case <-ctx.Done():
			// Solo los anuncios que no alcanzaron a responder se consideran
			// fallidos. Un peer que ya confirmó el COORDINATOR no debe aparecer
			// como fallido porque otro anuncio pendiente agotó el timeout.
			for _, peer := range peers {
				if !completed[peer.ID] {
					failed[peer.ID] = true
				}
			}
			return orderedFailures(peers, failed)
		}
	}

	return orderedFailures(peers, failed)
}

func (uc *BullyElectionUseCase) membershipSnapshot() (model.Node, []model.Node, error) {
	local := uc.membership.LocalNode()
	if err := local.Validate(); err != nil {
		return model.Node{}, nil, fmt.Errorf("invalid local node: %w", err)
	}

	peers := uc.membership.Peers()
	seen := make(map[model.NodeID]struct{}, len(peers))
	validPeers := make([]model.Node, 0, len(peers))
	for _, peer := range peers {
		if err := peer.Validate(); err != nil {
			return model.Node{}, nil, fmt.Errorf("invalid peer node: %w", err)
		}
		if peer.SameIdentity(local) {
			continue
		}
		if _, exists := seen[peer.ID]; exists {
			return model.Node{}, nil, fmt.Errorf("duplicate peer node id: %d", peer.ID)
		}
		seen[peer.ID] = struct{}{}
		validPeers = append(validPeers, peer)
	}

	return local, validPeers, nil
}

func (uc *BullyElectionUseCase) finishWithState(state model.ElectionState, coordinator *model.Node) {
	uc.mu.Lock()
	uc.inProgress = false
	uc.coordinator = coordinator
	uc.lastResult = model.ElectionResult{State: state, Coordinator: coordinator}
	uc.mu.Unlock()
	uc.syncRole()
}

func filterHigherPriority(local model.Node, peers []model.Node) []model.Node {
	higher := make([]model.Node, 0, len(peers))
	for _, peer := range peers {
		if peer.HasHigherPriorityThan(local) {
			higher = append(higher, peer)
		}
	}

	return higher
}

func countHigherPriority(local model.Node, peers []model.Node) int {
	return len(filterHigherPriority(local, peers))
}

func isKnownNode(candidate, local model.Node, peers []model.Node) bool {
	if candidate.SameIdentity(local) {
		return true
	}
	for _, peer := range peers {
		if candidate.SameIdentity(peer) {
			return true
		}
	}

	return false
}

func orderedFailures(peers []model.Node, failed map[model.NodeID]bool) []model.NodeID {
	failures := make([]model.NodeID, 0, len(failed))
	for _, peer := range peers {
		if failed[peer.ID] {
			failures = append(failures, peer.ID)
		}
	}

	return failures
}
