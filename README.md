# Guess Game - Kubernetes

Reimplementação da entrega da Unidade 1 (Docker Compose) usando conceitos de Kubernetes. O jogo é o mesmo ([guess_game](https://github.com/fams/guess_game)): um backend Flask que guarda uma senha e recebe tentativas de adivinhação, um banco Postgres, e um frontend React servido atrás de um NGINX.

As imagens já estão publicadas no Docker Hub (`mateusbsmg/guess-backend:1.0.0` e `mateusbsmg/guess-frontend:1.0.0`), prontas para uso - **não é necessário reconstruir nada** para rodar esta entrega.

## Arquitetura

```mermaid
flowchart TD
    U["usuário"] -->|"NodePort :30080"| FE["Service guess-game-frontend<br/>NGINX + build do React"]
    FE -->|"proxy_pass /create, /guess/, /health"| BE["Service guess-game-backend<br/>ClusterIP - load balancing nativo entre os Pods"]
    HPA["HPA<br/>CPU, 2 a 6 réplicas"] -.-> BE
    BE --> PG["Service guess-game-postgres<br/>ClusterIP → Pod Postgres<br/>PVC local-path, 1Gi"]
```

Diferença chave em relação ao Docker Compose: lá o NGINX tinha um `upstream` com os nomes fixos `backend1`/`backend2`. Em Kubernetes isso não existe mais (os Pods têm nomes dinâmicos e a quantidade varia com o HPA), então o balanceamento de carga passou para a camada nativa do **Service** do Kubernetes, que distribui as requisições entre todos os Pods saudáveis do backend automaticamente. O NGINX do frontend aponta só para o nome estável do Service (`guess-game-backend:5000`).

## Componentes instalados

| Componente | O que é | Por quê |
|---|---|---|
| **k3d** | Kubernetes (k3s) rodando dentro de containers Docker | Cluster local leve, sem precisar de VM |
| **Deployment** (postgres, backend, frontend) | Controlador que mantém N réplicas de cada Pod rodando | Self-healing automático (substitui o `restart: unless-stopped` do Compose) |
| **Service ClusterIP** (postgres, backend) | IP estável interno ao cluster | Descoberta de serviço e load balancing entre réplicas |
| **Service NodePort** (frontend) | Expõe uma porta fixa (30080) em todos os nós do cluster | Acesso externo ao frontend sem precisar de Ingress Controller |
| **PersistentVolumeClaim** (`local-path`) | Volume persistente para os dados do Postgres | Equivalente ao volume nomeado do Compose; sobrevive à recriação do Pod |
| **Secret** | Credenciais do Postgres (usuário/senha/database) | Evita credenciais em texto puro nos manifests |
| **ConfigMap** | Config do NGINX (`default.conf`) sobrescrita em tempo de execução | Permite reaproveitar a mesma imagem do frontend sem rebuild, trocando só o destino do proxy |
| **HorizontalPodAutoscaler (HPA)** | Escala o Deployment do backend com base em % de uso de CPU | Requisito obrigatório do trabalho |
| **metrics-server** | Já vem embutido no k3d | Fonte das métricas de CPU que o HPA consome |
| **initContainer** (`wait-for-postgres`) | Roda antes do container do backend, espera o Postgres responder | Evita que o backend suba antes do banco estar pronto |
| **startupProbe / readinessProbe / livenessProbe** | Checagens de saúde do backend e frontend | Controla quando um Pod entra no Service e quando precisa ser reiniciado |
| **Deployment Postgres com `strategy: Recreate`** | Estratégia de implantação | Necessário porque o volume (PVC `ReadWriteOnce`) não pode ser montado por dois Pods ao mesmo tempo; `RollingUpdate` (padrão) tentaria subir um Pod novo antes de matar o antigo e travaria |

## Pré-requisitos

Testado e validado com estas versões exatas - usar versões muito diferentes pode gerar
comportamento distinto do documentado aqui:

- Docker **29.9.2** rodando
- [k3d](https://k3d.io/) **v5.9.0** (usa k3s **v1.35.5**) - `winget install k3d.k3d --version 5.9.0`
- [kubectl](https://kubernetes.io/docs/tasks/tools/) **v1.36.1**
- [Helm](https://helm.sh/) **v4.3.3** - `winget install Helm.Helm --version 4.3.3`

Em Linux/macOS, instalar pela versão equivalente do instalador oficial de cada ferramenta
(script de instalação do k3d, Helm e kubectl), fixando a mesma versão.

## Como subir o cluster

```bash
k3d cluster create guess-game-cluster -p "30080:30080@server:0" --wait
```

O `-p "30080:30080@server:0"` mapeia a porta 30080 do host para a mesma porta no nó do cluster, que é onde o Service NodePort do frontend escuta.

## Como instalar a aplicação

```bash
kubectl create namespace guess-game
helm install guess-game ./k8s/helm/guess-game -n guess-game
```

Acompanhar o status:

```bash
kubectl get pods -n guess-game
kubectl get hpa -n guess-game
```

## Acessando o jogo

Frontend disponível em **http://localhost:30080**.

Endpoints do backend (proxied pelo NGINX):

```bash
curl -X POST http://localhost:30080/create -H "Content-Type: application/json" -d '{"password":"banana"}'
curl -X POST http://localhost:30080/guess/<game_id> -H "Content-Type: application/json" -d '{"guess":"banana"}'
curl http://localhost:30080/health
```

## Testando o autoscaling (HPA)

O HPA está configurado para manter o uso médio de CPU do backend em 50%, variando entre 2 e 6 réplicas (`k8s/helm/guess-game/values.yaml`, chave `backend.hpa`). Para gerar carga e observar o scale-up:

```bash
for i in $(seq 1 2000); do curl -s -o /dev/null -X POST http://localhost:30080/create -H "Content-Type: application/json" -d '{"password":"loadtest"}' & done
kubectl get hpa -n guess-game -w
```

Em alguns segundos o número de réplicas deve subir acima de 2. Depois que a carga cessa, o HPA aguarda um período de estabilização (padrão do Kubernetes, ~5 minutos) antes de reduzir as réplicas de volta.

## Atualizando a versão de uma imagem

Sem tocar em código, só trocando o valor no `values.yaml` (ou via `--set`):

```bash
helm upgrade guess-game ./k8s/helm/guess-game -n guess-game --set backend.tag=1.1.0
```

O Kubernetes faz o rollout da nova versão de forma gradual (`RollingUpdate`, padrão para backend e frontend), sem downtime perceptível.

## Solução de problemas

**Erro 500 em `/create` ou `/guess/...` depois que o Pod do Postgres reiniciar.**

O código-fonte do backend (`repository/postgres.py`, não alterado - ver regra do enunciado) abre uma única conexão com o Postgres na inicialização e não a recria se o banco cair e voltar. Isso foi identificado e documentado também na entrega da Unidade 1 (Docker Compose), e reproduz aqui pelo mesmo motivo. Os dados em si não se perdem (o volume persistente sobrevive normalmente); apenas a conexão do backend fica obsoleta. Mitigação:

```bash
kubectl rollout restart deployment/guess-game-backend -n guess-game
```

**O frontend não abre em `http://localhost:30080`.**

O mapeamento dessa porta só existe se o cluster foi criado com o comando exato deste README
(`k3d cluster create ... -p "30080:30080@server:0"`). Se já existir um cluster k3d de outra
atividade do curso e ele for reaproveitado em vez de criado do zero com esse comando, a porta
não estará mapeada. Conferir com `k3d cluster list` e, se necessário, recriar o cluster seguindo
o passo "Como subir o cluster" abaixo. Também vale checar se a porta 30080 já não está em uso por
outro processo na máquina.

**PVC fica `Pending` por mais de ~1 minuto após `helm install`.**

No k3d, o provisionador `local-path` usa o modo `WaitForFirstConsumer`: o volume só é criado quando o Pod do Postgres já foi agendado em um nó, e a imagem do provisionador pode levar alguns segundos para ser baixada na primeira execução do cluster. É esperado e se resolve sozinho.

## Desinstalando

```bash
helm uninstall guess-game -n guess-game
kubectl delete namespace guess-game
k3d cluster delete guess-game-cluster
```

## Estrutura do repositório

```
k8s/
  helm/
    guess-game/
      Chart.yaml
      values.yaml
      templates/
        postgres-secret.yaml
        postgres-pvc.yaml
        postgres-deployment.yaml
        postgres-service.yaml
        backend-deployment.yaml
        backend-service.yaml
        backend-hpa.yaml
        frontend-configmap.yaml
        frontend-deployment.yaml
        frontend-service.yaml
```
