# Open5GS 5G SA Core в Docker — Ansible

Плейбук поднимает на целевом хосте ядро Open5GS 5G SA (вариант **без SCP**, обнаружение
через NRF) в Docker Compose: `nrf, ausf, udm, udr, pcf, bsf, nssf, amf, smf, upf`,
плюс MongoDB и WebUI. Конфиги всех NF генерируются из шаблонов, так что PLMN, TAC,
S-NSSAI, пул адресов UE и DNN задаются переменными.

## Требования

* Контроллер: Python ≥ 3.10 и `python3-venv` — `make deps` сам ставит ansible-core
  (2.16–2.19) в `.venv` и коллекции в `./collections`; системный Ansible не нужен
* Цель: Ubuntu 22.04/24.04 или Debian 12, доступ по SSH и sudo, выход в интернет
  (образы с Docker Hub + apt при сборке образа UPF)

```bash
make deps        # или вручную: ansible-galaxy collection install -r requirements.yml -p ./collections
```

## Запуск

```bash
# правим адрес хоста
vim inventory.ini
# правим PLMN, пул UE, абонентов
vim group_vars/all.yml

ansible-playbook site.yml
```

Теги: `--tags docker` (только установка Docker), `--tags open5gs` (только ядро).

### Через make

Ядро разворачивается либо на удалённом хосте из `inventory.ini` (по SSH), либо
на этой же машине — `LOCAL=1` (inventory `inventory.local.ini`, спросит пароль sudo).

```bash
make up                  # deps → syntax-check → deploy
make up LOCAL=1          # то же, но на localhost
make core                # только ядро (после правки group_vars)
make diff                # dry-run с diff
make ps                  # статус контейнеров
make logs S="amf smf"    # последние N=200 строк
make logs-f S=upf        # логи в реальном времени (ssh)
make restart S=amf       # перезапуск сервиса (без S — всех)
make subscribers         # IMSI в MongoDB
make down / destroy      # остановить / снести вместе с базой
make help                # все цели
```

Переопределяются `INVENTORY`, `LIMIT`, `ARGS` (доп. флаги ansible-playbook), `DIR`.
В режиме `LOCAL=1` все цели (`ps`, `logs`, `down`…) тоже работают локально
через `sudo docker compose`, без SSH. Если Docker уже стоит — ставьте только ядро: `make core LOCAL=1`.
Использовать уже установленный Ansible вместо `.venv`: `make deploy VENV=`.

После прогона:

| Что | Где |
|---|---|
| N2 (NGAP/SCTP) для gNB | `<host>:38412` |
| N3 (GTP-U/UDP) для gNB | `<host>:2152` |
| WebUI | `http://<host>:9999`, `admin` / `1423` |
| Файлы развёртывания | `/opt/open5gs-docker` |

```bash
cd /opt/open5gs-docker
docker compose ps
docker compose logs -f amf smf upf
```

## Ключевые переменные

Полный список — `roles/open5gs/defaults/main.yml`.

| Переменная | По умолчанию | Назначение |
|---|---|---|
| `open5gs_version` | `2.7.7` | тег образов `gradiant/open5gs*` |
| `open5gs_mcc` / `open5gs_mnc` | `999` / `70` | PLMN |
| `open5gs_tac` / `open5gs_sst` / `open5gs_sd` | `1` / `1` / `""` | TAI и S-NSSAI |
| `open5gs_ue_subnet` / `open5gs_ue_gateway` | `10.45.0.0/16` / `10.45.0.1` | пул адресов UE |
| `open5gs_dnn` | `internet` | имя DNN/APN |
| `open5gs_n3_advertise` | IP хоста | адрес, который UPF объявляет в N3 |
| `open5gs_docker_subnet` | `10.33.33.0/24` | подсеть bridge-сети `open5gs` |
| `open5gs_subscribers` | `[]` | абоненты, заводятся в MongoDB идемпотентно |
| `open5gs_log_level` | `info` | уровень логирования всех NF |
| `open5gs_webui_admin_user` / `_password` | `admin` / `1423` | учётка WebUI; заводится плейбуком, т.к. сам WebUI в production-режиме её не создаёт. После смены — `make webui-reset` |

**`open5gs_n3_advertise`** — единственное, что почти всегда нужно поставить вручную,
если хост за NAT: gNB должен получить адрес, по которому он реально достанет UPF.

## Как устроена плоскость пользователя

UPF внутри контейнера поднимает tun-интерфейс `ogstun` и делает MASQUERADE для
подсети UE. Для этого:

* образ UPF собирается локально поверх `gradiant/open5gs` и доустанавливает
  `iproute2` + `iptables` (шаблон `upf-Dockerfile.j2`, скрипт `upf-entrypoint.sh.j2`);
* контейнер получает `cap_add: [NET_ADMIN, NET_RAW]`, `/dev/net/tun` и
  `net.ipv4.ip_forward=1`; privileged не требуется;
* на хосте включается `ip_forward` и загружаются модули `tun` и `sctp`
  (`sctp` нужен, чтобы Docker мог опубликовать SCTP-порт 38412).

Дальше трафик UE уходит через NAT докеровского bridge, то есть выход в интернет
работает «из коробки». Если нужен маршрутизируемый пул UE вместо двойного NAT —
отключите `open5gs_upf_nat` и прописывайте маршрут до `10.45.0.0/16` на хосте.

## Абоненты

```yaml
open5gs_subscribers:
  - imsi: "999700000000001"
    key:  "465B5CE8B199B49FAA5F0A2EE238A6BC"
    opc:  "E8ED289DEBA952E4283B54E88E6183CA"
    # amf: "8000"        # опционально
    # msisdn: "0000000001"
```

Записи вставляются скриптом `provision-subscribers.js` через `mongosh`;
существующие IMSI не перезаписываются (повторный прогон — no-op). Профиль по
умолчанию: 1 Gbps вверх/вниз, 5QI 9, PDU-сессия IPv4 на `open5gs_dnn`.
Править абонентов руками можно в WebUI.

## Проверка с UERANSIM

```bash
docker run --rm -it --cap-add NET_ADMIN --device /dev/net/tun \
  gradiant/ueransim:3.2.6 gnb --help
```

В конфиге gNB укажите `mcc/mnc/tac`, `linkIp`/`ngapIp`/`gtpIp` своего хоста и
`amfConfigs: [{address: <host>, port: 38412}]`. В конфиге UE — тот же IMSI, `key`,
`op` типа `OPC` и `opc` из `open5gs_subscribers`.

## Остановить / удалить

```bash
cd /opt/open5gs-docker
docker compose down            # остановить
docker compose down -v         # вместе с базой абонентов
```
