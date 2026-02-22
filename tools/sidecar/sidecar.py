#!/usr/bin/env python3
"""BAR Sidecar — Claude AI bridge for in-game chat commands.

Watches for chat messages from the game widget, reads game state,
calls the Claude API to interpret commands, and writes back orders
for the widget to execute.

Usage:
    python sidecar.py [--ipc-dir PATH] [--model MODEL]

Reads ANTHROPIC_API_KEY from .env file in the script directory or from environment.
"""

import argparse
import json
import logging
import os
import sys
import time
from pathlib import Path

import anthropic


def load_dotenv():
    """Load .env file from the script's directory."""
    env_path = Path(__file__).resolve().parent / ".env"
    if not env_path.exists():
        return
    with open(env_path, encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            key, _, value = line.partition("=")
            key = key.strip()
            value = value.strip().strip("'\"")
            if key and key not in os.environ:
                os.environ[key] = value


load_dotenv()

from game_knowledge import (
    COMMAND_SCHEMA,
    format_state_for_prompt,
    get_system_prompt,
)

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(message)s",
    datefmt="%H:%M:%S",
)
log = logging.getLogger("sidecar")

# Default IPC directory (under the Spring write directory)
DEFAULT_IPC_DIR = os.path.join(
    os.path.expanduser("~"),
    ".local", "state", "Beyond All Reason",
    "sidecar_ipc",
)

DEFAULT_MODEL = "claude-sonnet-4-6"  # fast for game use
POLL_INTERVAL = 0.5  # seconds between checks


class Sidecar:
    def __init__(self, ipc_dir: str, model: str):
        self.ipc_dir = Path(ipc_dir)
        self.chat_file = self.ipc_dir / "chat.json"
        self.state_file = self.ipc_dir / "state.json"
        self.commands_file = self.ipc_dir / "commands.json"
        self.model = model
        self.last_processed_id = 0
        self.conversation_history: list[dict] = []
        self.max_history = 20  # keep last N exchanges

        self.client = anthropic.Anthropic()
        log.info("Anthropic client initialized (model: %s)", self.model)

    def read_json(self, path: Path) -> dict | None:
        """Read and parse a JSON file, returning None on failure."""
        try:
            if not path.exists():
                return None
            text = path.read_text(encoding="utf-8")
            if not text.strip():
                return None
            return json.loads(text)
        except (json.JSONDecodeError, OSError) as e:
            log.debug("Failed to read %s: %s", path, e)
            return None

    def write_commands(self, commands: list[dict]) -> None:
        """Write commands.json atomically."""
        data = {"commands": commands}
        content = json.dumps(data, separators=(",", ":"))
        tmp_path = self.commands_file.with_suffix(".tmp")
        try:
            tmp_path.write_text(content, encoding="utf-8")
            tmp_path.replace(self.commands_file)
        except OSError:
            # Fallback: write directly
            self.commands_file.write_text(content, encoding="utf-8")

    def get_new_messages(self) -> list[dict]:
        """Check for new chat messages since last processed ID."""
        chat_data = self.read_json(self.chat_file)
        if not chat_data:
            return []

        messages = chat_data.get("messages", [])
        new_msgs = []
        for msg in messages:
            msg_id = msg.get("id", 0)
            if msg_id > self.last_processed_id:
                new_msgs.append(msg)

        return new_msgs

    def get_game_state(self) -> dict | None:
        """Read the current game state."""
        return self.read_json(self.state_file)

    def build_messages(self, chat_msg: dict, state: dict | None) -> list[dict]:
        """Build the messages array for the Claude API call."""
        # Format the game state as context
        state_text = ""
        if state:
            state_text = format_state_for_prompt(state)

        # Build the user message with context
        user_parts = []
        if state_text:
            user_parts.append(f"<game_state>\n{state_text}\n</game_state>\n")

        # Include position context
        pos_info = []
        if chat_msg.get("mark_x"):
            pos_info.append(
                f"Player placed a map marker at ({chat_msg['mark_x']:.0f}, {chat_msg['mark_z']:.0f})"
            )
        if chat_msg.get("camera_x"):
            pos_info.append(
                f"Player camera is at ({chat_msg['camera_x']:.0f}, {chat_msg['camera_z']:.0f})"
            )
        if pos_info:
            user_parts.append("Position context: " + "; ".join(pos_info))

        player = chat_msg.get("player", "Player")
        text = chat_msg.get("text", "")
        user_parts.append(f"\n{player}: {text}")

        user_content = "\n".join(user_parts)

        # Include conversation history for context
        messages = list(self.conversation_history)
        messages.append({"role": "user", "content": user_content})

        return messages

    def call_claude(self, messages: list[dict], msg_id: int) -> list[dict]:
        """Call the Claude API and parse the response into commands."""
        try:
            response = self.client.messages.create(
                model=self.model,
                max_tokens=1024,
                system=get_system_prompt(),
                messages=messages,
                output_config={
                    "format": {
                        "type": "json_schema",
                        "schema": COMMAND_SCHEMA,
                    }
                },
            )

            # Extract text response
            response_text = ""
            for block in response.content:
                if block.type == "text":
                    response_text = block.text
                    break

            if not response_text:
                log.warning("Empty response from Claude")
                return [{
                    "id": msg_id,
                    "type": "status",
                    "chat_response": "I didn't understand that. Try again?",
                }]

            # Parse the JSON response
            parsed = json.loads(response_text)
            commands = parsed.get("commands", [])

            # Always override the command ID with the message ID.
            # Claude's structured output may generate id=0 for all commands,
            # and the widget deduplicates by ID.
            for cmd in commands:
                cmd["id"] = msg_id

            # Store conversation for context
            user_msg = messages[-1]
            self.conversation_history.append(user_msg)
            self.conversation_history.append({
                "role": "assistant",
                "content": response_text,
            })

            # Trim history
            if len(self.conversation_history) > self.max_history * 2:
                self.conversation_history = self.conversation_history[-(self.max_history * 2):]

            return commands

        except anthropic.APIError as e:
            log.error("Claude API error: %s", e)
            return [{
                "id": msg_id,
                "type": "status",
                "chat_response": "API error, check sidecar logs.",
            }]
        except json.JSONDecodeError as e:
            log.error("Failed to parse Claude response as JSON: %s", e)
            log.error("Raw response: %s", response_text[:500] if response_text else "empty")
            return [{
                "id": msg_id,
                "type": "status",
                "chat_response": "Failed to parse AI response.",
            }]

    def process_message(self, msg: dict) -> None:
        """Process a single chat message."""
        msg_id = msg.get("id", 0)
        text = msg.get("text", "")
        player = msg.get("player", "?")

        log.info("Processing message #%d from %s: %s", msg_id, player, text)

        # Read current game state
        state = self.get_game_state()
        if not state:
            log.warning("No game state available")

        # Build API messages
        messages = self.build_messages(msg, state)

        # Call Claude
        commands = self.call_claude(messages, msg_id)

        if commands:
            log.info("Writing %d commands", len(commands))
            for cmd in commands:
                log.info("  -> %s: %s", cmd.get("type"), cmd.get("chat_response", ""))

            # Read existing commands and append (widget tracks processed IDs)
            existing = self.read_json(self.commands_file)
            all_commands = []
            if existing and existing.get("commands"):
                all_commands = existing["commands"]
            all_commands.extend(commands)

            self.write_commands(all_commands)

        self.last_processed_id = msg_id

    def run(self) -> None:
        """Main polling loop."""
        log.info("Sidecar starting...")
        log.info("IPC directory: %s", self.ipc_dir)
        log.info("Watching for chat messages...")

        # Ensure IPC directory exists
        self.ipc_dir.mkdir(parents=True, exist_ok=True)

        # Find the latest message ID to avoid replaying old messages
        chat_data = self.read_json(self.chat_file)
        if chat_data:
            messages = chat_data.get("messages", [])
            if messages:
                self.last_processed_id = max(m.get("id", 0) for m in messages)
                log.info("Starting from message ID %d", self.last_processed_id)

        while True:
            try:
                new_messages = self.get_new_messages()
                for msg in new_messages:
                    self.process_message(msg)

                time.sleep(POLL_INTERVAL)

            except KeyboardInterrupt:
                log.info("Shutting down...")
                break
            except Exception as e:
                log.error("Unexpected error: %s", e, exc_info=True)
                time.sleep(2)  # back off on errors


def main():
    parser = argparse.ArgumentParser(description="BAR Claude AI Sidecar")
    parser.add_argument(
        "--ipc-dir",
        default=DEFAULT_IPC_DIR,
        help="Path to the IPC directory (default: %(default)s)",
    )
    parser.add_argument(
        "--model",
        default=DEFAULT_MODEL,
        help="Claude model to use (default: %(default)s)",
    )
    args = parser.parse_args()

    # Check for API key
    if not os.environ.get("ANTHROPIC_API_KEY"):
        log.error("ANTHROPIC_API_KEY environment variable not set")
        log.error("Set it with: export ANTHROPIC_API_KEY=your-key-here")
        sys.exit(1)

    sidecar = Sidecar(args.ipc_dir, args.model)
    sidecar.run()


if __name__ == "__main__":
    main()
