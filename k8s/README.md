# k3s에 WarehousePG 배포

릴리스 RPM을 Rocky Linux 9 이미지에 설치해 단일 노드 k3s에 클러스터로 올립니다. 코디네이터 Pod 1개와 세그먼트 Pod 여러 개(기본 3개 × 프라이머리 4개)로 구성되며, 5432 포트는 지정한 노드 주소(예: VPN 주소)에서만 열립니다.

## 배포

k3s 노드에서 root로 실행합니다. Docker, `envsubst`, `openssl`, `ssh-keygen`이 필요합니다.

```bash
cp k8s/deploy.env.example k8s/deploy.env   # 노드 이름, 접속 주소, 대역, 자원 수정 (git 제외)
make k8s-image                             # RPM -> 이미지 -> k3s로 가져오기
make k8s-deploy
```

`k8s-image`는 `output/artifacts/`의 RPM을 쓰고, 없으면 GitHub 릴리스에서 내려받아 SHA256을 확인합니다. 두 명령 모두 다시 실행해도 데이터와 암호는 유지됩니다. 단, **이미지나 Pod 설정이 바뀌면 Pod가 하나씩 교체되면서 DB가 여러 번 재시작됩니다.**

## 접속

| 항목 | 값 |
|---|---|
| 주소 | `CLIENT_BIND_IP:5432`, DB `warehouse` |
| 사용자 | `ADMIN_USER` (CREATEDB, CREATEROLE. 슈퍼유저 아님) |
| 암호 | `SECRETS_DIR/admin-password` |

- `gpadmin`(슈퍼유저)은 원격 접속이 거부됩니다. 관리 작업은 Pod 안에서 합니다.
  `kubectl -n warehousepg exec -it whpg-coordinator-0 -- bash -ic 'psql warehouse'`
- 배포 후 `admin-password` 파일만 바꿔도 DB 암호는 바뀌지 않습니다. `ALTER ROLE`로 바꿉니다.
- DB 접속은 TLS를 쓰지 않습니다. VPN처럼 암호화된 구간에서만 엽니다.

## 접근 제한

- `hostPort`를 `CLIENT_BIND_IP`에만 걸고, NetworkPolicy와 `pg_hba.conf`에서 `CLIENT_CIDR`만 허용합니다. 노드에 도달하는 경로(인터페이스) 차단은 노드 방화벽의 몫입니다.
- 다른 네임스페이스의 Pod가 접속하려면 NetworkPolicy와 `/data/coordinator/gpseg-1/pg_hba.conf`에 모두 추가합니다(`gpstop -u`로 반영).
- 나가는 통신은 DNS와 클러스터 내부만 허용합니다. **PXF, `s3://`, `gpfdist`로 외부 데이터를 읽으려면 egress 규칙을 추가해야 합니다.**

## 동작

- 세그먼트 Pod는 비특권 sshd(2222)를 띄우고, 코디네이터가 처음 한 번만 `gpinitsystem`을, 이후에는 `gpstart`를 실행합니다. 기존 데이터가 일부라도 있으면 초기화하지 않고 멈춥니다.
- 코디네이터는 10초마다 모든 인스턴스를 확인하고, 세 번 연속 응답이 없으면 클러스터를 재시작합니다. **실행 중인 쿼리는 중단됩니다.**
- 직접 `gpstop` 하려면 먼저 코디네이터 Pod에서 `touch /data/.whpg-maintenance`로 자동 재시작을 끄고, 끝나면 파일을 지웁니다.
- Pod IP가 바뀌므로 모든 등록은 호스트명으로 합니다. 같은 Pod를 가리키는 Service를 추가하면 역방향 DNS가 둘이 되어 내부 인증이 깨질 수 있습니다.

## 제약

- 미러와 대기 코디네이터가 없습니다. 세그먼트 Pod 하나가 멈추면 복구될 때까지 DB 전체를 쓸 수 없습니다.
- 백업은 포함되지 않습니다. 데이터는 `DATA_ROOT`의 한 디스크에만 있습니다.
- `SEGMENT_HOSTS`, `PRIMARIES_PER_HOST`는 초기화 후 바꿀 수 없습니다.
- `SHARED_BUFFERS`, `*_VMEM_MB`는 초기화 때만 적용됩니다. 이후에는 `gpconfig`로 바꿉니다.
- 노드의 커널 설정은 바꾸지 않습니다. Greenplum 권장값인 `vm.overcommit_memory=2`는 노드 전체에 영향을 주므로, 대신 vmem 한도와 Pod 메모리 제한을 씁니다.

## 초기화 실패 시

`DATA_ROOT/coordinator-0/gpAdminLogs/`에서 원인을 확인합니다. 다시 초기화하려면 StatefulSet 두 개를 지우고, **데이터가 필요 없는지 확인한 뒤** `DATA_ROOT` 아래 디렉터리를 비우고 `make k8s-deploy`를 실행합니다.

## 제거

`kubectl delete namespace warehousepg` 후 PV(`warehousepg-*`)를 지웁니다. `DATA_ROOT`의 데이터는 남습니다. 같은 데이터로 다시 배포할 때도 PV를 먼저 지워야 합니다.
