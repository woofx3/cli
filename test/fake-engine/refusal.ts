/** An error the way the engine throws a refusal: its marker is the name and starts the message. */
export function refusal(marker: string, reason: string): Error {
  const error = new Error(`${marker}: ${reason}`);
  error.name = marker;
  return error;
}
