import { EditorState } from "@codemirror/state";
import { css, html, LitElement, TemplateResult } from "lit";
import { customElement, property, state } from "lit/decorators.js";
import {
  createEditorState,
  ensureJsonState,
  toJson,
  type Json,
  type Method,
  type MethodList,
} from "skir-codemirror-plugin";

import { classMap } from "lit/directives/class-map.js";
import { repeat } from "lit/directives/repeat.js";
import "./editor.js";
import { Editor } from "./editor.js";
import { generateLlmsTxt } from "./llms/llms_doc_generator.js";
import {
  formatStreamingError,
  getMethodStreamingMode,
  invokeResponseStreamingMethod,
} from "./streaming_client.js";

@customElement("skir-studio-app")
export class App extends LitElement {
  static override styles = css`
    @import url("https://fonts.googleapis.com/css2?family=IBM+Plex+Mono:wght@400;500;600;700&family=Press+Start+2P&display=swap");

    :host {
      --bg: #f3f1e8;
      --bg-panel: #fffdf7;
      --bg-panel-2: #efecdf;
      --ink: #111111;
      --muted: #545454;
      --line: #232323;
      --line-bright: #000000;
      --accent: #111111;
      --accent-soft: #e7e3d6;
      --warm-soft: #faf8f0;
      --error-soft: #f5e9e9;
      --ok-soft: #f3eee1;

      display: block;
      position: relative;
      min-height: 100vh;
      width: 100%;
      font-family: "IBM Plex Mono", monospace;
      background:
        radial-gradient(
            circle at 18% 14%,
            rgba(0, 0, 0, 0.14) 0,
            transparent 2px
          )
          0 0 / 38px 38px,
        radial-gradient(
            circle at 74% 26%,
            rgba(0, 0, 0, 0.08) 0,
            transparent 1.5px
          )
          0 0 / 29px 29px,
        linear-gradient(180deg, #fcfaf2 0%, var(--bg) 100%);
      color: var(--ink);
      overflow: hidden;
    }

    :host::before,
    :host::after {
      content: "";
      position: absolute;
      inset: 0;
      pointer-events: none;
    }

    :host::before {
      background: linear-gradient(
        180deg,
        transparent,
        rgba(0, 0, 0, 0.025) 45%,
        transparent
      );
      opacity: 0.8;
    }

    :host::after {
      background: repeating-linear-gradient(
        180deg,
        rgba(0, 0, 0, 0.035) 0,
        rgba(0, 0, 0, 0.035) 1px,
        transparent 1px,
        transparent 4px
      );
      opacity: 0.1;
    }

    * {
      box-sizing: border-box;
    }

    .app {
      position: relative;
      z-index: 1;
      height: 100vh;
      min-height: 0;
      max-width: 1240px;
      margin: 0 auto;
      padding: 1rem;
      display: flex;
      flex-direction: column;
      gap: 1rem;
    }

    h1 {
      margin: 0;
      border: 2px solid var(--line-bright);
      background: linear-gradient(180deg, #fffef8 0%, #f1ede0 100%);
      box-shadow:
        8px 8px 0 rgba(0, 0, 0, 0.12),
        inset 0 0 0 1px rgba(0, 0, 0, 0.04);
      padding: 1rem 1.1rem;
      font-family: "Press Start 2P", monospace;
      font-size: clamp(0.96rem, 2vw, 1.35rem);
      line-height: 1.45;
      letter-spacing: 0.08em;
      text-transform: uppercase;
      text-shadow: 2px 2px 0 rgba(0, 0, 0, 0.08);
    }

    h1 a {
      display: flex;
      align-items: center;
      gap: 1rem;
      color: inherit;
      text-decoration: none;
      width: 100%;
    }

    .header-text {
      white-space: nowrap;
      overflow: hidden;
      text-overflow: ellipsis;
    }

    .header-icon {
      width: 2.6rem;
      height: 2.6rem;
      flex-shrink: 0;
      display: grid;
      place-items: center;
      border: 2px solid var(--accent);
      background: #ffffff;
      box-shadow: 4px 4px 0 rgba(0, 0, 0, 0.12);
      font-size: 1.2rem;
    }

    .service-section {
      display: grid;
      grid-template-columns: 2fr 1fr auto;
      flex-wrap: wrap;
      gap: 0.75rem;
      align-items: end;
      padding: 0.95rem;
      background: var(--bg-panel);
      border: 2px solid var(--line);
      box-shadow:
        6px 6px 0 rgba(0, 0, 0, 0.1),
        inset 0 0 0 1px rgba(0, 0, 0, 0.03);
    }

    .input-group {
      display: flex;
      flex-direction: column;
      gap: 0.36rem;
      min-width: 0;
      flex: 1;
    }

    .input-group.url-input {
      flex: 2;
      min-width: 0;
    }

    .button-group {
      display: flex;
      flex-direction: column;
      min-width: 160px;
      justify-content: flex-end;
    }

    label {
      font-size: 0.72rem;
      color: var(--muted);
      text-transform: uppercase;
      letter-spacing: 0.1em;
    }

    input[type="text"],
    input[type="password"] {
      width: 100%;
      border: 1px solid var(--line);
      border-radius: 0;
      background: #fffef9;
      color: var(--ink);
      padding: 0.72rem 0.78rem;
      font-size: 0.84rem;
      font-family: "IBM Plex Mono", monospace;
      outline: none;
      transition:
        border-color 120ms ease,
        box-shadow 120ms ease;
    }

    input[type="text"]:focus,
    input[type="password"]:focus {
      border-color: var(--accent);
      box-shadow: 0 0 0 2px rgba(0, 0, 0, 0.12);
    }

    input:-webkit-autofill,
    input:-webkit-autofill:hover,
    input:-webkit-autofill:focus,
    input:-webkit-autofill:active {
      -webkit-box-shadow: 0 0 0 30px #fffef9 inset !important;
      box-shadow: 0 0 0 30px #fffef9 inset !important;
      -webkit-text-fill-color: var(--ink) !important;
      caret-color: var(--ink);
    }

    .method-section {
      padding: 0.8rem 0.95rem;
      background: var(--bg-panel);
      border: 2px solid var(--line);
      box-shadow:
        6px 6px 0 rgba(0, 0, 0, 0.1),
        inset 0 0 0 1px rgba(0, 0, 0, 0.03);
      display: flex;
      align-items: center;
      gap: 0.75rem;
      flex-wrap: wrap;
    }

    .doc-badge-wrapper {
      position: relative;
      display: inline-flex;
    }

    .doc-badge {
      display: inline-flex;
      align-items: center;
      justify-content: center;
      width: 18px;
      height: 18px;
      background: #fffef9;
      color: var(--ink);
      border: 1px solid var(--line);
      border-radius: 0;
      font-size: 0.7rem;
      font-weight: 600;
      cursor: help;
      transition:
        background-color 120ms ease,
        color 120ms ease;
    }

    .doc-badge-wrapper:hover .doc-badge {
      background: var(--accent);
      color: #fff;
    }

    .doc-badge-wrapper .tooltip {
      visibility: hidden;
      position: absolute;
      top: 100%;
      left: 50%;
      transform: translateX(-50%);
      margin-top: 0.5rem;
      padding: 0.55rem 0.65rem;
      background: var(--bg-panel);
      color: var(--ink);
      border: 1px solid var(--line);
      border-radius: 0;
      font-size: 0.74rem;
      font-weight: 400;
      line-height: 1.45;
      white-space: pre-wrap;
      min-width: 250px;
      max-width: 400px;
      z-index: 1000;
      opacity: 0;
      transition:
        opacity 0.2s ease,
        visibility 0.2s ease;
      font-family: inherit;
      box-shadow: 4px 4px 0 rgba(0, 0, 0, 0.12);
    }

    .doc-badge-wrapper .tooltip::before {
      content: "";
      position: absolute;
      bottom: 100%;
      left: 0;
      right: 0;
      height: 0.5rem;
    }

    .doc-badge-wrapper .tooltip::after {
      content: "";
      position: absolute;
      bottom: 100%;
      left: 50%;
      transform: translateX(-50%);
      border: 6px solid transparent;
      border-bottom-color: var(--line);
    }

    .doc-badge-wrapper:hover .tooltip {
      visibility: visible;
      opacity: 1;
    }

    select {
      width: min(460px, 100%);
      padding: 0.72rem 2.3rem 0.72rem 0.78rem;
      border: 1px solid var(--line);
      border-radius: 0;
      font-size: 0.84rem;
      background-color: #fffef9;
      color: var(--ink);
      min-width: 200px;
      font-family: inherit;
      appearance: none;
      background-image: url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='12' height='12' viewBox='0 0 12 12'%3E%3Cpath fill='%23111111' d='M6 8.825L1.175 4 2.238 2.938 6 6.7 9.763 2.938 10.825 4z'/%3E%3C/svg%3E");
      background-repeat: no-repeat;
      background-position: right 1em top 50%;
      cursor: pointer;
      transition:
        border-color 120ms ease,
        box-shadow 120ms ease;
    }

    select:hover {
      border-color: var(--line-bright);
    }

    select:focus {
      border-color: var(--accent);
      box-shadow: 0 0 0 2px rgba(0, 0, 0, 0.12);
    }

    .content-section {
      flex: 1;
      min-height: 0;
      display: flex;
      flex-direction: row;
      flex-wrap: nowrap;
      overflow: hidden;
      background: var(--bg-panel);
      border: 2px solid var(--line);
      box-shadow:
        6px 6px 0 rgba(0, 0, 0, 0.1),
        inset 0 0 0 1px rgba(0, 0, 0, 0.03);
    }

    .request-panel,
    .response-panel {
      flex: 0 0 50%;
      max-width: 50%;
      width: 50%;
      min-width: 0;
      min-height: 0;
      display: flex;
      flex-direction: column;
      background: #faf7ee;
      border-right: 1px solid var(--line);
      box-sizing: border-box;
    }

    .response-panel {
      border-right: none;
    }

    .panel-header {
      padding: 0.8rem 0.95rem;
      background: repeating-linear-gradient(
        180deg,
        #f7f3e7 0,
        #f7f3e7 2px,
        var(--bg-panel-2) 2px,
        var(--bg-panel-2) 4px
      );
      border-bottom: 1px solid var(--line-bright);
      font-weight: 600;
      color: var(--ink);
      display: flex;
      justify-content: space-between;
      align-items: center;
      min-height: 3.4rem;
      height: 3.4rem;
      box-sizing: border-box;
      font-family: "Press Start 2P", monospace;
      font-size: 0.66rem;
      line-height: 1.4;
      text-transform: uppercase;
      letter-spacing: 0.1em;
    }

    .latency-display {
      font-weight: normal;
      color: var(--muted);
      font-size: 0.7rem;
      font-family: "IBM Plex Mono", monospace;
      letter-spacing: 0;
      text-transform: none;
    }

    .panel-content {
      flex: 1;
      overflow: auto;
      min-height: 0;
      background: #faf7ee;
    }

    skir-studio-editor {
      height: 100%;
      display: block;
      min-height: 200px;
    }

    skir-studio-editor[auto-height] {
      height: auto;
      min-height: 0;
    }

    .mode-badge {
      display: inline-flex;
      align-items: center;
      padding: 0.22rem 0.5rem;
      background: var(--bg-panel-2);
      border: 1px solid var(--line);
      font-size: 0.68rem;
      font-weight: 600;
      letter-spacing: 0.08em;
      text-transform: uppercase;
      color: var(--ink);
    }

    .stop-button {
      background: var(--ink);
      border-color: var(--line-bright);
      color: #fffef9;
    }

    .stop-button:hover {
      background: #3a3a3a;
      border-color: #3a3a3a;
      color: #ffffff;
    }

    .stream-status {
      display: inline-flex;
      align-items: center;
      gap: 0.42rem;
    }

    .stream-dot {
      width: 7px;
      height: 7px;
      background: var(--ink);
      display: inline-block;
      animation: skir-pulse 1.1s ease-in-out infinite;
    }

    @keyframes skir-pulse {
      0%,
      100% {
        opacity: 1;
      }
      50% {
        opacity: 0.25;
      }
    }

    .stream-cards {
      display: flex;
      flex-direction: column;
      gap: 0.85rem;
      padding: 0.85rem;
    }

    .stream-card {
      border: 1px solid var(--line);
      background: var(--bg-panel);
      box-shadow: 4px 4px 0 rgba(0, 0, 0, 0.08);
      overflow: hidden;
    }

    .stream-card-header {
      display: flex;
      justify-content: space-between;
      align-items: center;
      padding: 0.36rem 0.65rem;
      background: var(--bg-panel-2);
      border-bottom: 1px solid var(--line);
      font-size: 0.72rem;
      font-family: "IBM Plex Mono", monospace;
    }

    .stream-card-index {
      font-weight: 700;
      color: var(--ink);
    }

    .stream-card-time {
      color: var(--muted);
    }

    .stream-listening,
    .stream-empty {
      display: flex;
      align-items: center;
      justify-content: center;
      gap: 0.5rem;
      padding: 0.9rem 1rem 1.25rem;
      color: var(--muted);
      font-size: 0.76rem;
    }

    .stream-empty {
      padding: 2rem 1.25rem;
    }

    button {
      padding: 0.6rem 1rem;
      background: #fffef9;
      color: var(--ink);
      border: 1px solid var(--line);
      border-radius: 0;
      font-size: 0.78rem;
      text-transform: uppercase;
      letter-spacing: 0.08em;
      cursor: pointer;
      transition:
        background-color 120ms ease,
        border-color 120ms ease,
        color 120ms ease;
      font-family: "IBM Plex Mono", monospace;
    }

    button:hover {
      background: var(--accent);
      color: #fff;
      border-color: var(--accent);
    }

    button:active {
      filter: brightness(0.98);
    }

    button:disabled {
      opacity: 0.6;
      cursor: not-allowed;
      background: #ece7da;
      border-color: var(--line);
      color: var(--muted);
    }

    .send-button {
      background: #fffef9;
      border-color: var(--line);
      color: var(--ink);
      padding: 0.45rem 0.78rem;
      font-size: 0.72rem;
    }

    .send-button:hover {
      background: var(--accent);
      color: #fff;
      border-color: var(--accent);
    }

    .error {
      padding: 0.75rem 1rem;
      background: var(--error-soft);
      color: var(--ink);
      border: 1px solid var(--line);
      margin: 1rem;
      border-radius: 0;
      font-size: 0.8rem;
      word-wrap: break-word;
      overflow-wrap: break-word;
    }

    .panel-content .error {
      margin: 1rem 1.5rem;
      max-height: 300px;
      overflow-y: auto;
    }

    .hidden {
      display: none;
    }

    .loading {
      display: flex;
      align-items: center;
      justify-content: center;
      padding: 2rem;
      color: var(--muted);
      font-family: inherit;
      background: var(--ok-soft);
    }

    .zero-state {
      display: flex;
      align-items: center;
      justify-content: center;
      padding: 3rem 2rem;
      color: var(--muted);
      text-align: center;
      font-size: 0.8rem;
      font-family: inherit;
      border: 2px solid var(--line);
      background: var(--bg-panel);
      box-shadow:
        6px 6px 0 rgba(0, 0, 0, 0.1),
        inset 0 0 0 1px rgba(0, 0, 0, 0.03);
    }

    @media (max-width: 768px) {
      .service-section {
        grid-template-columns: 1fr;
        align-items: stretch;
      }

      .input-group {
        min-width: unset;
      }

      h1 {
        padding: 0.9rem;
      }
    }

    /* ------------------------------------------------------------------ */
    /* llms.txt button + panel                                             */
    /* ------------------------------------------------------------------ */

    .llms-txt-button {
      margin-left: auto;
      padding: 0.45rem 0.78rem;
      font-size: 0.7rem;
      background: #fffef9;
      border-color: var(--line);
      color: var(--accent);
      font-family: "IBM Plex Mono", monospace;
      letter-spacing: 0.08em;
    }

    .llms-txt-button:hover {
      background: var(--accent);
      border-color: var(--accent);
      color: #fff;
    }

    .llms-doc-overlay {
      position: fixed;
      inset: 0;
      background: rgba(17, 17, 17, 0.4);
      z-index: 500;
      display: flex;
      align-items: stretch;
      justify-content: flex-end;
    }

    .llms-doc-panel {
      width: 55%;
      min-width: 440px;
      max-width: 880px;
      background: var(--bg-panel);
      border-left: 2px solid var(--line);
      display: flex;
      flex-direction: column;
      overflow: hidden;
      box-shadow: -6px 0 0 rgba(0, 0, 0, 0.08);
    }

    .llms-doc-panel-header {
      display: flex;
      align-items: center;
      justify-content: space-between;
      padding: 0.65rem 1.25rem;
      border-bottom: 1px solid var(--line-bright);
      background: repeating-linear-gradient(
        180deg,
        #f7f3e7 0,
        #f7f3e7 2px,
        var(--bg-panel-2) 2px,
        var(--bg-panel-2) 4px
      );
      font-size: 0.72rem;
      font-weight: 700;
      text-transform: uppercase;
      letter-spacing: 0.08em;
      color: var(--accent);
      font-family: "Press Start 2P", monospace;
      flex-shrink: 0;
    }

    .llms-close-button {
      padding: 0.1rem 0.45rem;
      font-size: 1.1rem;
      line-height: 1;
      background: transparent;
      border-color: var(--line);
      color: var(--muted);
    }

    .llms-close-button:hover {
      background: var(--accent);
      border-color: var(--accent);
      color: #fff;
    }

    .llms-doc-panel-body {
      flex: 1;
      overflow-y: auto;
      padding: 1.25rem;
      display: flex;
      flex-direction: column;
      gap: 1rem;
    }

    .llms-doc-intro {
      margin: 0;
      font-size: 0.8rem;
      line-height: 1.7;
      color: var(--muted);
    }

    .llms-doc-intro a {
      color: var(--accent);
      text-decoration: none;
    }

    .llms-doc-intro a:hover {
      text-decoration: underline;
    }

    .llms-doc-auth-reminder {
      padding: 0.75rem 1rem;
      background: var(--error-soft);
      border: 1px solid var(--line);
      border-radius: 0;
      font-size: 0.78rem;
      line-height: 1.7;
      color: var(--ink);
      display: flex;
      flex-direction: column;
      gap: 0.5rem;
    }

    .llms-doc-auth-reminder code {
      font-family: "IBM Plex Mono", monospace;
      background: #fffef9;
      border: 1px solid var(--line);
      padding: 0.2rem 0.5rem;
      border-radius: 0;
      font-size: 0.85em;
      width: fit-content;
    }

    .llms-doc-actions {
      display: flex;
      gap: 0.5rem;
      flex-shrink: 0;
    }

    .llms-doc-actions button {
      padding: 0.35rem 0.9rem;
      font-size: 0.78rem;
    }

    .llms-doc-content {
      margin: 0;
      padding: 1rem;
      background: #fffef9;
      border: 1px solid var(--line);
      border-radius: 0;
      font-family: "IBM Plex Mono", monospace;
      font-size: 0.72rem;
      line-height: 1.6;
      color: var(--ink);
      white-space: pre-wrap;
      word-break: break-all;
      overflow-x: auto;
    }
  `;

  override render(): TemplateResult {
    return html` <div class="app">
      <h1>
        <a href="/">
          <span class="header-icon">🐙</span>
          <span class="header-text">RPC Studio</span>
        </a>
      </h1>
      ${this.renderServiceUrlSelector()} ${this.renderContent()}
      ${this.llmsDocPanelOpen ? this.renderLlmsDocPanel() : ""}
    </div>`;
  }

  private renderContent(): TemplateResult {
    const { methodList, selectedMethod } = this;
    if (methodList.kind === "zero-state") {
      return html`<div class="zero-state">
        Enter a service URL above and click "Get Methods" to get started
      </div>`;
    } else if (methodList.kind === "loading") {
      return html`<div class="loading">Loading methods...</div>`;
    } else if (methodList.kind === "error") {
      return html`<div class="error">${methodList.message}</div>`;
    }
    const isActivelyStreaming =
      selectedMethod?.response.kind === "stream" &&
      selectedMethod.response.status === "streaming";

    return html`
      ${this.renderMethodSelector(methodList.methods)}
      <div class="content-section">
        <div class="request-panel">
          <div
            class=${classMap({ "panel-header": true, hidden: !selectedMethod })}
          >
            Request
            ${
              isActivelyStreaming && selectedMethod
                ? html`<button
                    class="send-button stop-button"
                    @click=${(): void => this.onStopStream(selectedMethod)}
                  >
                    ■ Stop Stream
                  </button>`
                : html`<button
                    class="send-button"
                    ?disabled=${selectedMethod?.response.kind === "loading"}
                    @click=${(): Promise<void> => this.onSend()}
                  >
                    Send Request
                  </button>`
            }
          </div>
          <div
            class=${classMap({
              "panel-content": true,
              hidden: !selectedMethod,
            })}
          >
            <skir-studio-editor id="request-editor"></skir-studio-editor>
          </div>
        </div>
        <div
          class="response-panel ${classMap({
            hidden: !selectedMethod || selectedMethod.response.kind !== "ok",
          })}"
        >
          <div class="panel-header">
            Response
            ${
              selectedMethod && selectedMethod.response.kind === "ok"
                ? html`<span class="latency-display"
                    >${selectedMethod.response.latencyMillis}ms</span
                  >`
                : ""
            }
          </div>
          <div class="panel-content">
            <skir-studio-editor id="response-editor"></skir-studio-editor>
          </div>
        </div>
        ${
          selectedMethod && selectedMethod.response.kind === "stream"
            ? this.renderStreamResponsePanel(selectedMethod.response)
            : ""
        }
        ${
          selectedMethod && selectedMethod.response.kind === "loading"
            ? html`<div class="response-panel">
                <div class="panel-header">Response</div>
                <div class="loading">Waiting for response...</div>
              </div>`
            : ""
        }
        ${
          selectedMethod && selectedMethod.response.kind === "error"
            ? html`<div class="response-panel">
                <div class="panel-header">Response</div>
                <div class="error">${selectedMethod.response.message}</div>
              </div>`
            : ""
        }
      </div>
    `;
  }

  private renderStreamResponsePanel(
    streamResp: StreamResponseState,
  ): TemplateResult {
    const count = streamResp.messages.length;
    const countLabel = `${count} ${count === 1 ? "message" : "messages"}`;
    let statusBadge: TemplateResult;
    switch (streamResp.status) {
      case "streaming":
        statusBadge = html`<span class="latency-display stream-status">
          <span class="stream-dot"></span>
          Streaming · ${countLabel}
        </span>`;
        break;
      case "completed":
        statusBadge = html`<span class="latency-display stream-status">
          Done ·
          ${countLabel}${
            streamResp.totalDurationMillis !== undefined
              ? ` · ${formatDuration(streamResp.totalDurationMillis)}`
              : ""
          }
        </span>`;
        break;
      case "cancelled":
        statusBadge = html`<span class="latency-display stream-status">
          Stopped ·
          ${countLabel}${
            streamResp.totalDurationMillis !== undefined
              ? ` · ${formatDuration(streamResp.totalDurationMillis)}`
              : ""
          }
        </span>`;
        break;
      case "error":
        statusBadge = html`<span class="latency-display stream-status">
          Error${count > 0 ? ` · ${countLabel}` : ""}
        </span>`;
        break;
    }

    return html`<div class="response-panel">
      <div class="panel-header">Response ${statusBadge}</div>
      <div class="panel-content" id="stream-panel-content">
        ${
          count > 0
            ? html`<div class="stream-cards">
                ${repeat(
                  streamResp.messages,
                  (entry) => entry.index,
                  (entry) => html`
                    <div class="stream-card">
                      <div class="stream-card-header">
                        <span class="stream-card-index">#${entry.index}</span>
                        <span class="stream-card-time"
                          >+${formatDuration(entry.elapsedMillis)}</span
                        >
                      </div>
                      <skir-studio-editor
                        auto-height
                        .state=${entry.editorState}
                      ></skir-studio-editor>
                    </div>
                  `,
                )}
              </div>`
            : ""
        }
        ${
          streamResp.status === "streaming" && count === 0
            ? html`<div class="loading">Waiting for stream messages...</div>`
            : ""
        }
        ${
          streamResp.status === "streaming" && count > 0
            ? html`<div class="stream-listening">
                <span class="stream-dot"></span>
                Listening for more messages...
              </div>`
            : ""
        }
        ${
          streamResp.status === "completed" && count === 0
            ? html`<div class="stream-empty">
                Stream completed (0 messages received).
              </div>`
            : ""
        }
        ${
          streamResp.status === "cancelled" && count === 0
            ? html`<div class="stream-empty">
                Stream stopped (0 messages received).
              </div>`
            : ""
        }
        ${
          streamResp.status === "error" && streamResp.errorMessage
            ? html`<div class="error">${streamResp.errorMessage}</div>`
            : ""
        }
      </div>
    </div>`;
  }

  private renderServiceUrlSelector(): TemplateResult {
    const onClick = () => {
      let serviceUrl =
        this.renderRoot.querySelector<HTMLInputElement>("#service-url")!.value;
      try {
        const url = new URL(serviceUrl);
        url.search = "";
        url.hash = "";
        serviceUrl = url.toString();
      } catch {}

      const authorizationHeader =
        this.renderRoot.querySelector<HTMLInputElement>(
          "#authorization-header",
        )!.value;

      this.serviceSpec = {
        serviceUrl,
        authorizationHeader,
      };
      this.getMethodList();
    };

    return html`<div class="service-section">
      <div class="input-group url-input">
        <label for="service-url">Service URL</label>
        <input
          type="text"
          id="service-url"
          placeholder="https://api.example.com"
          .value="${this.serviceSpec.serviceUrl}"
        />
      </div>

      <div class="input-group">
        <label for="authorization-header">Authorization Header</label>
        <input
          type="password"
          autocomplete="off"
          placeholder="Bearer your-token-here"
          id="authorization-header"
          .value="${this.serviceSpec.authorizationHeader}"
        />
      </div>

      <div class="button-group">
        <button @click=${onClick}>Get Methods</button>
      </div>
    </div>`;
  }

  private renderMethodSelector(
    methods: readonly MethodBundle[],
  ): TemplateResult {
    const onChange = (event: Event): void => {
      const select = event.target as HTMLSelectElement;
      if (select.value === "") {
        this.selectedMethod = undefined;
      } else {
        const index = parseInt(select.value, 10);
        const target = methods[index];
        if (target && !target.method.requestStream) {
          this.selectMethod(target);
        }
      }
    };
    const selectedMode = this.selectedMethod
      ? getMethodStreamingMode(this.selectedMethod.method)
      : undefined;

    return html`<div class="method-section">
      <label for="method">Select Method</label>
      <select id="method" @change=${onChange}>
        <option value="" ?selected=${!this.selectedMethod}>
          Choose a method...
        </option>
        ${methods.map((bundle, index) => {
          const mode = getMethodStreamingMode(bundle.method);
          const isUnsupported =
            mode === "request-streaming" || mode === "bidi-streaming";
          return html`<option
            value="${index}"
            ?disabled=${isUnsupported}
            ?selected=${
              this.selectedMethod?.method.number === bundle.method.number &&
              this.selectedMethod?.method.method === bundle.method.method
            }
          >
            ${formatMethodOptionLabel(bundle.method)}
          </option>`;
        })}
      </select>
      ${
        selectedMode === "response-streaming"
          ? html`<span class="mode-badge">Response Stream</span>`
          : ""
      }
      ${
        this.selectedMethod?.method.doc
          ? html`<div class="doc-badge-wrapper">
              <div class="doc-badge">?</div>
              <div class="tooltip">${this.selectedMethod.method.doc}</div>
            </div>`
          : ""
      }
      <button
        class="llms-txt-button"
        @click=${(): void => {
          this.llmsDocPanelOpen = true;
        }}
      >
        llms.txt
      </button>
    </div>`;
  }

  private renderLlmsDocPanel(): TemplateResult {
    if (this.methodList.kind !== "ok") return html``;

    const { serviceUrl, authorizationHeader } = this.serviceSpec;
    const hasAuth = authorizationHeader.trim() !== "";
    const methodList: MethodList = {
      methods: this.methodList.methods.map((b) => b.method),
    };
    const text = generateLlmsTxt(
      methodList,
      serviceUrl,
      hasAuth ? "auth" : "no-auth",
    );

    const onCopy = async () => {
      await navigator.clipboard.writeText(text);
      this.llmsDocCopied = true;
      setTimeout(() => {
        this.llmsDocCopied = false;
      }, 2000);
    };

    const onDownload = () => {
      const blob = new Blob([text], { type: "text/plain" });
      const url = URL.createObjectURL(blob);
      const a = document.createElement("a");
      a.href = url;
      a.download = "llms.txt";
      a.click();
      URL.revokeObjectURL(url);
    };

    const onClose = () => {
      this.llmsDocPanelOpen = false;
    };

    return html`
      <div
        class="llms-doc-overlay"
        @click=${(e: Event) => {
          if (e.target === e.currentTarget) onClose();
        }}
      >
        <div class="llms-doc-panel">
          <div class="llms-doc-panel-header">
            <span>llms.txt</span>
            <button class="llms-close-button" @click=${onClose}>×</button>
          </div>
          <div class="llms-doc-panel-body">
            <p class="llms-doc-intro">
              Pass this text file to your AI assistant's context to let it
              understand and call this service's API directly.
            </p>
            ${
              hasAuth
                ? html`<div class="llms-doc-auth-reminder">
                    ⚠&nbsp; This service requires bearer token authentication.
                    The AI agent will need the token set in the shell
                    environment where it runs commands:
                    <code>export MY_API_BEARER_TOKEN="your-token-here"</code>
                  </div>`
                : ""
            }
            <div class="llms-doc-actions">
              <button @click=${onDownload}>⬇ Download</button>
              <button @click=${onCopy}>
                ${this.llmsDocCopied ? "✓ Copied!" : "Copy"}
              </button>
            </div>
            <pre class="llms-doc-content">${text}</pre>
          </div>
        </div>
      </div>
    `;
  }

  override disconnectedCallback(): void {
    super.disconnectedCallback();
    this.cancelAllActiveStreams();
  }

  protected override firstUpdated(): void {
    // Auto-fetch methods if opened via `?studio` or `?skir-studio`
    const thisUrl = new URL(document.location.href);
    if (
      thisUrl.searchParams.has("skir-studio") ||
      thisUrl.searchParams.has("studio")
    ) {
      void this.getMethodList();
    }
  }

  private cancelAllActiveStreams(): void {
    if (this.methodList.kind !== "ok") {
      return;
    }
    for (const bundle of this.methodList.methods) {
      if (
        bundle.response.kind === "stream" &&
        bundle.response.status === "streaming"
      ) {
        bundle.response.cancel?.();
      }
    }
  }

  private async getMethodList(): Promise<void> {
    const { serviceUrl, authorizationHeader } = this.serviceSpec;
    if (
      this.methodList.kind === "loading" &&
      this.methodList.serviceUrl === serviceUrl
    ) {
      return;
    }
    this.cancelAllActiveStreams();
    const listUrl = new URL(serviceUrl);
    listUrl.search = "list";
    this.methodList = { kind: "loading", serviceUrl };
    try {
      const response = await fetch(listUrl.toString(), {
        method: "GET",
        headers: {
          "Content-Type": "application/json",
          Authorization: authorizationHeader,
        },
      });

      if (!response.ok) {
        throw new Error(`HTTP error! status: ${response.status}`);
      }
      const data = await response.text();
      const methodList = tryParseMethodList(data);
      if (methodList === null) {
        throw new Error("The URL does not seem to point to a skir service");
      }
      const methods = methodList.methods.map((method) => ({
        method,
        reqEditorState: createEditorState({
          schema: method.request,
          theme: "white",
        }),
        response: { kind: "zero-state" } as ResponseState,
      }));
      methods.sort((a, b) => a.method.method.localeCompare(b.method.method));
      this.methodList = { kind: "ok", methods };
    } catch (error) {
      console.error("Error getting method list: ", error);
      const message =
        error instanceof Error ? error.message : "Unknown error occurred";
      this.methodList = { kind: "error", message };
    }
    this.selectedMethod = undefined;
  }

  private selectMethod(method: MethodBundle): void {
    const { requestEditor, responseEditor } = this;
    if (!requestEditor || !responseEditor) {
      console.warn("Editors not found, cannot select method.");
      return;
    }
    const oldMethod = this.selectedMethod;
    if (oldMethod) {
      // Save the editor state for the request and the response. This way we can
      // restore it later if the user switches back to this method.
      oldMethod.reqEditorState = requestEditor.state;
      if (oldMethod.response.kind === "ok") {
        oldMethod.response.editorState = responseEditor.state;
      }
    }
    this.selectedMethod = method;
    requestEditor.state = method.reqEditorState;
    if (method.response.kind === "ok") {
      responseEditor.state = method.response.editorState;
    }
  }

  private onStopStream(methodBundle: MethodBundle): void {
    if (
      methodBundle.response.kind === "stream" &&
      methodBundle.response.status === "streaming"
    ) {
      methodBundle.response.cancel?.();
      this.requestUpdate();
    }
  }

  private parseValidatedRequestJson(
    requestEditor: Editor,
    method: Method,
  ): Json {
    const jsonState = ensureJsonState(requestEditor.view, method.request);

    const errors = jsonState.parseResult.errors.concat(
      jsonState.validationResult?.errors ?? [],
    );
    if (errors.length > 0) {
      const firstError = errors[0];
      const line = requestEditor.state.doc.lineAt(firstError.segment.start);
      const lineNumber = line.number; // 1-based
      const columnNumber = firstError.segment.start - line.from + 1;
      throw new Error(
        `Line ${lineNumber}, column ${columnNumber}: ${firstError.message}`,
      );
    }

    return toJson(jsonState.parseResult.value!);
  }

  private async onSend(): Promise<void> {
    const { serviceUrl, authorizationHeader } = this.serviceSpec;
    const { requestEditor, responseEditor } = this;
    if (!requestEditor || !responseEditor) {
      console.warn("Editors not found, cannot send request.");
      return;
    }
    const { selectedMethod } = this;
    if (!selectedMethod || selectedMethod.response.kind === "loading") {
      return;
    }
    if (
      selectedMethod.response.kind === "stream" &&
      selectedMethod.response.status === "streaming"
    ) {
      return;
    }

    const { method } = selectedMethod;
    const mode = getMethodStreamingMode(method);
    if (mode === "request-streaming" || mode === "bidi-streaming") {
      selectedMethod.response = {
        kind: "error",
        message: `Method '${method.method}' uses client request streaming and cannot be invoked from Studio.`,
      };
      this.requestUpdate();
      return;
    }

    if (mode === "response-streaming") {
      await this.onSendResponseStream(selectedMethod, requestEditor);
      return;
    }

    selectedMethod.response = { kind: "loading" };
    this.requestUpdate();
    try {
      const reqJson = this.parseValidatedRequestJson(requestEditor, method);

      let fetchUrl: string;
      let fetchOptions: RequestInit;

      if (this.sendWithGet) {
        const bodyJson = JSON.stringify({
          method: method.method,
          request: reqJson,
        });
        fetchUrl = `${serviceUrl}?${encodeURIComponent(bodyJson)}`;
        fetchOptions = {
          method: "GET",
          headers: {
            Authorization: authorizationHeader,
          },
        };
      } else {
        fetchUrl = serviceUrl;
        fetchOptions = {
          method: "POST",
          headers: {
            "Content-Type": "application/json",
            Authorization: authorizationHeader,
          },
          body: JSON.stringify(
            {
              method: method.method,
              request: reqJson,
            },
            null,
            2,
          ),
        };
      }

      const t0 = Date.now();
      const response = await fetch(fetchUrl, fetchOptions);
      const latencyMillis = Math.max(Date.now() - t0, 0);

      if (!response.ok) {
        let errorMessage = `HTTP error ${response.status}`;
        try {
          const responseBody = await response.text();
          if (responseBody) {
            errorMessage += `: ${responseBody}`;
          }
        } catch (_bodyError) {
          // If we can't read the body, just use the status
        }
        throw new Error(errorMessage);
      }
      const data = (await response.json()) as Json;
      const respEditorState = createEditorState({
        schema: method.response,
        readOnly: true,
        json: data,
        theme: "white",
      });
      selectedMethod.response = {
        kind: "ok",
        response: data,
        editorState: respEditorState,
        latencyMillis: latencyMillis,
      };
      // Render the response in the response editor
      responseEditor.state = respEditorState;
    } catch (error) {
      console.error("Error sending request: ", error);
      selectedMethod.response = {
        kind: "error",
        message: error instanceof Error ? error.message : "Unknown error",
      };
    }
    this.requestUpdate();
  }

  private async onSendResponseStream(
    methodBundle: MethodBundle,
    requestEditor: Editor,
  ): Promise<void> {
    const { serviceUrl, authorizationHeader } = this.serviceSpec;
    const { method } = methodBundle;

    let reqJson: Json;
    try {
      reqJson = this.parseValidatedRequestJson(requestEditor, method);
    } catch (error) {
      methodBundle.response = {
        kind: "error",
        message: error instanceof Error ? error.message : "Unknown error",
      };
      this.requestUpdate();
      return;
    }

    const startedAtMillis = Date.now();
    let cancelledByUser = false;

    const streamState: StreamResponseState = {
      kind: "stream",
      status: "streaming",
      messages: [],
      startedAtMillis,
    };
    methodBundle.response = streamState;
    this.requestUpdate();

    try {
      const call = invokeResponseStreamingMethod({
        serviceUrl,
        authorizationHeader,
        method,
        requestJson: reqJson,
      });

      streamState.cancel = (): void => {
        if (cancelledByUser || streamState.status !== "streaming") {
          return;
        }
        cancelledByUser = true;
        streamState.status = "cancelled";
        streamState.totalDurationMillis = Math.max(
          Date.now() - startedAtMillis,
          0,
        );
        call.cancel("Stopped by user in RPC Studio");
      };

      for await (const item of call) {
        if (cancelledByUser || methodBundle.response !== streamState) {
          break;
        }
        const shouldAutoScroll = this.isStreamPanelNearBottom(
          methodBundle,
          streamState.messages.length === 0,
        );
        const editorState = createEditorState({
          schema: method.response,
          readOnly: true,
          json: item,
          theme: "white",
        });
        streamState.messages = [
          ...streamState.messages,
          {
            index: streamState.messages.length + 1,
            elapsedMillis: Math.max(Date.now() - startedAtMillis, 0),
            response: item,
            editorState,
          },
        ];
        this.requestUpdate();
        if (shouldAutoScroll) {
          void this.updateComplete.then(() => {
            if (this.selectedMethod === methodBundle) {
              const panel = this.renderRoot.querySelector<HTMLElement>(
                "#stream-panel-content",
              );
              if (panel) {
                panel.scrollTop = panel.scrollHeight;
              }
            }
          });
        }
      }

      if (!cancelledByUser && methodBundle.response === streamState) {
        streamState.status = "completed";
        streamState.totalDurationMillis = Math.max(
          Date.now() - startedAtMillis,
          0,
        );
        this.requestUpdate();
      }
    } catch (error) {
      if (cancelledByUser || methodBundle.response !== streamState) {
        return;
      }
      console.error("Error in response stream: ", error);
      streamState.status = "error";
      streamState.totalDurationMillis = Math.max(
        Date.now() - startedAtMillis,
        0,
      );
      streamState.errorMessage = formatStreamingError(error);
      this.requestUpdate();
    }
  }

  private isStreamPanelNearBottom(
    methodBundle: MethodBundle,
    isFirstMessage: boolean,
  ): boolean {
    if (this.selectedMethod !== methodBundle) {
      return false;
    }
    if (isFirstMessage) {
      return true;
    }
    const panel = this.renderRoot.querySelector<HTMLElement>(
      "#stream-panel-content",
    );
    if (!panel) {
      return true;
    }
    return panel.scrollHeight - panel.scrollTop - panel.clientHeight < 64;
  }

  @state()
  private llmsDocPanelOpen = false;
  @state()
  private llmsDocCopied = false;

  @state()
  private serviceSpec: ServiceSpec = {
    serviceUrl: getDefaultServiceUrl(),
    authorizationHeader: "",
  };
  @state()
  private methodList: MethodListState = { kind: "zero-state" };
  @state()
  private selectedMethod?: MethodBundle;

  // For testing that services work when using GET instead of POST
  @property({ type: Boolean, attribute: "send-with-get" })
  sendWithGet: boolean = false;

  private get requestEditor(): Editor | null {
    return this.renderRoot.querySelector<Editor>("#request-editor");
  }

  private get responseEditor(): Editor | null {
    return this.renderRoot.querySelector<Editor>("#response-editor");
  }
}

interface ServiceSpec {
  serviceUrl: string;
  authorizationHeader: string;
}

interface StreamMessageEntry {
  readonly index: number;
  readonly elapsedMillis: number;
  readonly response: Json;
  readonly editorState: EditorState;
}

interface StreamResponseState {
  kind: "stream";
  status: "streaming" | "completed" | "cancelled" | "error";
  messages: StreamMessageEntry[];
  readonly startedAtMillis: number;
  totalDurationMillis?: number;
  errorMessage?: string;
  cancel?: () => void;
}

type ResponseState =
  | {
      kind: "zero-state";
    }
  | {
      kind: "loading";
    }
  | {
      kind: "ok";
      response: Json;
      editorState: EditorState;
      latencyMillis: number;
    }
  | StreamResponseState
  | {
      kind: "error";
      message: string;
    };

interface MethodBundle {
  method: Method;
  reqEditorState: EditorState;
  response: ResponseState;
}

type MethodListState =
  | {
      kind: "zero-state";
    }
  | {
      kind: "loading";
      serviceUrl: string;
    }
  | {
      kind: "ok";
      methods: MethodBundle[];
    }
  | {
      kind: "error";
      message: string;
    };

function tryParseMethodList(jsonCode: string): MethodList | null {
  try {
    const data = JSON.parse(jsonCode);
    if (data && Array.isArray(data.methods)) {
      return data as MethodList;
    } else {
      return null;
    }
  } catch {
    return null;
  }
}

function formatMethodOptionLabel(method: Method): string {
  switch (getMethodStreamingMode(method)) {
    case "unary":
      return method.method;
    case "response-streaming":
      return `${method.method} (response stream)`;
    case "request-streaming":
      return `${method.method} (request stream — unsupported)`;
    case "bidi-streaming":
      return `${method.method} (bidi stream — unsupported)`;
  }
}

function formatDuration(millis: number): string {
  if (millis < 1000) {
    return `${millis}ms`;
  }
  return `${(millis / 1000).toFixed(2)}s`;
}

function getDefaultServiceUrl(): string {
  const currentUrl = new URL(document.location.href);
  if (currentUrl.searchParams.has("serviceUrl")) {
    return currentUrl.searchParams.get("serviceUrl") || "";
  }
  currentUrl.search = "";
  return currentUrl.toString();
}

declare global {
  interface HTMLElementTagNameMap {
    "skir-studio-app": App;
  }
}
