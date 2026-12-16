---
name: train
description: Прежняя команда в VS Code открывает тренажёр понятий и передаёт аргументы в навык trainer.
argument-hint: "[необязательно: понятие или карта]"
disable-model-invocation: true
related: [WP-629]
version: 0.1.1
layer: L2
status: experimental
browser_safe: false
triggers:
  slash: [/train]
routing:
  executor: sonnet
  deterministic: false
agents: single
interaction: multi-step
gates_required: []
gates_enforced: []
gates_rationale: Совместимость с прежней локальной командой тренажёра.
audience: user
runs_on: [claude, kimi, codex]
---

# Прежний вызов тренажёра понятий

## When to use

Пользователь явно вызвал старую локальную команду `/train`. Основная команда тренажёра во всех клиентах — `/trainer`.

## Algorithm

Открой [инструкцию тренажёра](../trainer/SKILL.md) и выполни её с теми же аргументами пользователя: `$ARGUMENTS`. Сохрани текущее упражнение и ход разговора. Второй ввод команды для этого не нужен.
