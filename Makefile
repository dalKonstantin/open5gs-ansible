# Open5GS 5G SA core in Docker — обёртка над Ansible.
#
#   make up LOCAL=1  # развернуть на этой же машине (спросит пароль sudo)
#   make deps      # один раз: .venv с ansible-core + коллекции в ./collections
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

LOCAL     ?=
INVENTORY ?= $(if $(LOCAL),inventory.local.ini,inventory.ini)
LIMIT     ?= open5gs
DIR       ?= /opt/open5gs-docker
ARGS      ?=
S         ?=
N         ?= 200
DB        ?= open5gs

# Ansible ставится в локальный venv: системный (apt) обычно слишком старый.
# PYTHON — интерпретатор для venv; ANSIBLE_CORE — ограничение версии.
# Свой Ansible ≥ 2.16 уже есть? -> make deploy VENV=
PYTHON       ?= python3
VENV         ?= .venv
ANSIBLE_CORE ?= ansible-core>=2.16,<2.20
BIN          := $(if $(VENV),$(CURDIR)/$(VENV)/bin/)

# LOCAL=1: playbook спрашивает пароль sudo (-K), эксплуатационные команды
# выполняются прямо тут через sudo, без ssh/ansible.
# Если sudo без пароля — make up LOCAL=1 BECOME_ASK=
BECOME_ASK ?= $(if $(LOCAL),-K)
PLAYBOOK  := $(BIN)ansible-playbook -i $(INVENTORY) --limit $(LIMIT) $(BECOME_ASK) $(ARGS) site.yml
ifeq ($(LOCAL),)
RUN       := $(BIN)ansible $(LIMIT) -i $(INVENTORY) -b -m ansible.builtin.shell -a
COMPOSE   := cd $(DIR) && docker compose
else
RUN       := bash -c
COMPOSE   := cd $(DIR) && sudo docker compose
endif

# Первый хост группы — для интерактивных команд (logs -f, ssh, shell).
# Вычисляется лениво, только когда нужен.
HOST = $(shell $(BIN)ansible-inventory -i $(INVENTORY) --list 2>/dev/null | python3 -c \
  'import json,sys; d=json.load(sys.stdin); h=d.get("$(LIMIT)",{}).get("hosts") or ["$(LIMIT)"]; print(h[0])' 2>/dev/null)
SSH_TARGET = $(shell $(BIN)ansible-inventory -i $(INVENTORY) --host $(HOST) 2>/dev/null | python3 -c \
  'import json,sys; v=json.load(sys.stdin); u=v.get("ansible_user"); h=v.get("ansible_host","$(HOST)"); print((u+"@" if u else "")+h)' 2>/dev/null)
ifeq ($(LOCAL),)
SSH = target='$(SSH_TARGET)'; [ -n "$$target" ] || { echo "Не удалось определить хост из $(INVENTORY) (сначала make deps)"; exit 1; }; ssh -t "$$target"
else
SSH = bash -c
endif

.PHONY: help venv deps check lint ping up deploy docker core diff ps logs logs-f \
        restart down destroy shell ssh subscribers webui-reset clean

clean: ## Удалить .venv и ./collections
	rm -rf $(VENV) collections

help: ## Показать список целей
	@awk 'BEGIN{FS=":.*## "} /^[a-zA-Z_-]+:.*## /{printf "  \033[36m%-12s\033[0m %s\n",$$1,$$2}' $(MAKEFILE_LIST)

## --- подготовка -------------------------------------------------------------

venv: $(if $(VENV),$(VENV)/.stamp) ## Создать .venv с ansible-core

$(VENV)/.stamp:
	@$(PYTHON) -m venv $(VENV) || { echo "Не удалось создать venv: sudo apt install python3-venv"; exit 1; }
	$(VENV)/bin/pip install -q --upgrade pip
	$(VENV)/bin/pip install -q '$(ANSIBLE_CORE)'
	@touch $@
	@$(VENV)/bin/ansible --version | head -1

deps: venv ## venv + коллекции из requirements.yml в ./collections
	$(BIN)ansible-galaxy collection install -r requirements.yml -p ./collections

check: venv ## Проверка синтаксиса плейбука
	$(BIN)ansible-playbook -i $(INVENTORY) --syntax-check site.yml

lint: ## ansible-lint (если установлен)
	@command -v $(BIN)ansible-lint >/dev/null || { echo "ansible-lint не установлен: $(BIN)pip install ansible-lint"; exit 1; }
	$(BIN)ansible-lint site.yml

ping: venv ## Проверить SSH/sudo до хостов
	$(BIN)ansible $(LIMIT) -i $(INVENTORY) -b $(BECOME_ASK) -m ansible.builtin.ping

## --- развёртывание ----------------------------------------------------------

up: deps check deploy ## Полный цикл: deps → check → deploy

deploy: venv ## Прогнать site.yml (Docker + Open5GS)
	$(PLAYBOOK)

docker: venv ## Только установка Docker
	$(PLAYBOOK) --tags docker

core: venv ## Только ядро Open5GS (конфиги, образ UPF, compose)
	$(PLAYBOOK) --tags open5gs

diff: venv ## Dry-run с diff изменений
	$(PLAYBOOK) --check --diff

## --- эксплуатация -----------------------------------------------------------

ps: ## Статус контейнеров
	$(RUN) '$(COMPOSE) ps'

logs: ## Последние N строк логов (S="amf smf")
	$(RUN) '$(COMPOSE) logs --no-color --tail $(N) $(S)'

logs-f: ## Логи в реальном времени по SSH (S="amf smf upf")
	$(SSH) 'cd $(DIR) && sudo docker compose logs -f --tail $(N) $(S)'

restart: ## Перезапустить сервисы (S="amf smf" или все)
	$(RUN) '$(COMPOSE) restart $(S)'

down: ## Остановить ядро (база абонентов сохраняется)
	$(RUN) '$(COMPOSE) down'

destroy: ## Остановить и удалить volumes (база абонентов!)
	@read -p "Удалить контейнеры и базу абонентов на $(LIMIT)? [y/N] " a; [[ $$a == [yY] ]]
	$(RUN) '$(COMPOSE) down -v'

subscribers: ## Список IMSI в MongoDB
	$(RUN) '$(COMPOSE) exec -T mongo mongosh --quiet $(DB) --eval "db.subscribers.find({},{_id:0,imsi:1}).forEach(d=>print(d.imsi))"'

webui-reset: venv ## Пересоздать учётку WebUI (admin/1423 или из group_vars)
	$(RUN) '$(COMPOSE) exec -T mongo mongosh --quiet $(DB) --eval "db.accounts.deleteMany({})"'
	$(PLAYBOOK) --tags webui-admin

ssh: ## SSH на первый хост в каталог развёртывания
	$(SSH) 'cd $(DIR); exec $$SHELL -l'

shell: ## Шелл в контейнере S (например S=amf)
	@[ -n "$(S)" ] || { echo "Укажи сервис: make shell S=amf"; exit 1; }
	$(SSH) 'cd $(DIR) && sudo docker compose exec $(S) bash || sudo docker compose exec $(S) sh'
