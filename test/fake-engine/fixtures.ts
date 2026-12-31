// The credentials the fake engine accepts. test/integration.sh reads them from
// here, so they exist once. They open nothing but this server.

export const CLIENT_ID = "01234567-89ab-cdef-0123-456789abcdef";
export const CLIENT_SECRET = "5ec2e7".padEnd(64, "0");
export const REGISTRATION_TOKEN = "test-registration-token";
export const API_KEY = `wx3_${CLIENT_ID.replaceAll("-", "")}_${CLIENT_SECRET}`;
