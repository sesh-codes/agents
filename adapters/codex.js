  createPromptSuggestions(sessionState) {
    if (!sessionState.clientCapabilities.airClient || !promptSuggestionsEnabled()) return void 0;
    return new PromptSuggestionGenerator(
      this.codexAcpClient.appServerClient,
      async (text) => {
        await new ACPSessionConnection(this.connection, sessionState.sessionId).update({
          sessionUpdate: "session_info_update",
          _meta: promptSuggestionsMeta(text)
        });
      }
    );
  }
