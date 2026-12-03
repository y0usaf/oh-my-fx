import { afterAll } from "bun:test";
import { killLiveTmuxSessions } from "./tmux-helpers";

afterAll(killLiveTmuxSessions);
