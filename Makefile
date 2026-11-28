# Open5GS 5G SA core in Docker — обёртка над Ansible.
#
#   make deps      # один раз: коллекции Ansible
#   make up        # развернуть всё (Docker + ядро)
#   make ps        # статус контейнеров
#   make logs      # логи (S="amf smf upf" — выбрать сервисы)
#
# Переопределяемые переменные:
#   INVENTORY=inventory.ini  LIMIT=open5gs  ARGS="-v --check ..."
#   DIR=/opt/open5gs-docker  S="amf smf"   N=200

SHELL       := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c
.DEFAULT_GOAL := help

INVENTORY ?= inventory.ini
LIMIT     ?= open5gs
DIR       ?= /opt/open5gs-docker
ARGS      ?=
S         ?=
N         ?= 200
DB        ?= open5gs

PLAYBOOK  := ansible-playbook -i $(INVENTORY) --limit $(LIMIT) $(ARGS) site.yml
ADHOC     := ansible $(LIMIT) -i $(INVENTORY) -b -m ansible.builtin.shell
COMPOSE   := cd $(DIR) && docker compose

# Первый хост группы — для интерактивных команд (logs -f, ssh, shell).
# Вычисляется лениво, только когда нужен.
HOST = $(shell ansible-inventory -i $(INVENTORY) --list 2>/dev/null | python3 -c \
  'import json,sys; d=json.load(sys.stdin); h=d.get("$(LIMIT)",{}).get("hosts") or ["$(LIMIT)"]; print(h[0])' 2>/dev/null)
SSH_TARGET = $(shell ansible-inventory -i $(INVENTORY) --host $(HOST) 2>/dev/null | python3 -c \
  'import json,sys; v=json.load(sys.stdin); u=v.get("ansible_user"); h=v.get("ansible_host","$(HOST)"); print((u+"@" if u else "")+h)' 2>/dev/null)
SSH = target='$(SSH_TARGET)'; [ -n "$$target" ] || { echo "Не удалось определить хост из $(INVENTORY) (ansible установлен?)"; exit 1; }; ssh -t "$$target"

.PHONY: help deps check lint ping up deploy docker core diff ps logs logs-f \
        restart down destroy shell ssh subscribers

help: ## Показать список целей
	@awk 'BEGIN{FS=":.*## "} /^[a-zA-Z_-]+:.*## /{printf "  \033[36m%-12s\033[0m %s\n",$$1,$$2}' $(MAKEFILE_LIST)

## --- подготовка -------------------------------------------------------------

deps: ## Установить коллекции из requirements.yml
	ansible-galaxy collection install -r requirements.yml

check: ## Проверка синтаксиса плейбука
	ansible-playbook -i $(INVENTORY) --syntax-check site.yml

lint: ## ansible-lint (если установлен)
	@command -v ansible-lint >/dev/null || { echo "ansible-lint не установлен: pip install ansible-lint"; exit 1; }
	ansible-lint site.yml

ping: ## Проверить SSH/sudo до хостов
	ansible $(LIMIT) -i $(INVENTORY) -b -m ansible.builtin.ping

## --- развёртывание ----------------------------------------------------------

up: deps check deploy ## Полный цикл: deps → check → deploy

deploy: ## Прогнать site.yml (Docker + Open5GS)
	$(PLAYBOOK)

docker: ## Только установка Docker
	$(PLAYBOOK) --tags docker

core: ## Только ядро Open5GS (конфиги, образ UPF, compose)
	$(PLAYBOOK) --tags open5gs

diff: ## Dry-run с diff изменений
	$(PLAYBOOK) --check --diff

## --- эксплуатация -----------------------------------------------------------

ps: ## Статус контейнеров
	$(ADHOC) -a '$(COMPOSE) ps'

logs: ## Последние N строк логов (S="amf smf")
	$(ADHOC) -a '$(COMPOSE) logs --no-color --tail $(N) $(S)'

logs-f: ## Логи в реальном времени по SSH (S="amf smf upf")
	$(SSH) 'cd $(DIR) && sudo docker compose logs -f --tail $(N) $(S)'

restart: ## Перезапустить сервисы (S="amf smf" или все)
	$(ADHOC) -a '$(COMPOSE) restart $(S)'

down: ## Остановить ядро (база абонентов сохраняется)
	$(ADHOC) -a '$(COMPOSE) down'

destroy: ## Остановить и удалить volumes (база абонентов!)
	@read -p "Удалить контейнеры и базу абонентов на $(LIMIT)? [y/N] " a; [[ $$a == [yY] ]]
	$(ADHOC) -a '$(COMPOSE) down -v'

subscribers: ## Список IMSI в MongoDB
	$(ADHOC) -a '$(COMPOSE) exec -T mongo mongosh --quiet $(DB) --eval "db.subscribers.find({},{_id:0,imsi:1}).forEach(d=>print(d.imsi))"'

ssh: ## SSH на первый хост в каталог развёртывания
	$(SSH) 'cd $(DIR); exec $$SHELL -l'

shell: ## Шелл в контейнере S (например S=amf)
	@[ -n "$(S)" ] || { echo "Укажи сервис: make shell S=amf"; exit 1; }
	$(SSH) 'cd $(DIR) && sudo docker compose exec $(S) bash || sudo docker compose exec $(S) sh'
