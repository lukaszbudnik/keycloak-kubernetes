import { expect, test } from "@playwright/test";

const KEYCLOAK_URL = process.env.KEYCLOAK_URL || "https://auth.localhost";
const API_URL = process.env.API_URL || "https://api.localhost";

async function signIn(page, username, password) {
  await page.getByRole("button", { name: "Sign in" }).click();
  await expect(page).toHaveURL(new RegExp(`^${KEYCLOAK_URL.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}/realms/hotel/`));
  await page.locator("#username").fill(username);
  await page.locator("#password").fill(password);
  await page.locator("#kc-login").click();
  await expect(page).toHaveURL(/^http:\/\/localhost:5173\/?/);
}

test.describe("Keycloak + hotel-spa + haproxy-auth-gateway E2E", () => {
  test("Keycloak OIDC discovery and unauthenticated API denial work", async ({ request }) => {
    const discovery = await request.get(
      `${KEYCLOAK_URL}/realms/hotel/.well-known/openid-configuration`
    );
    expect(discovery.status()).toBe(200);
    const oidc = await discovery.json();
    expect(oidc.issuer).toBe(`${KEYCLOAK_URL}/realms/hotel`);

    const unauth = await request.get(`${API_URL}/camarero`);
    expect(unauth.status()).toBe(403);
  });

  test("julio (camarero role only) can call camarero but gets 403 on cocinera and doncella", async ({
    page,
  }) => {
    await page.goto("/");
    await expect(page.getByRole("heading", { name: "Please sign in!" })).toBeVisible();

    await signIn(page, "julio", "julio");

    await expect(page.getByRole("heading", { name: /Welcome Julio/i })).toBeVisible();
    await expect(page.getByTestId("user-roles")).toContainText("camarero");

    // Verify SSO session persists across page reload (check-sso)
    await page.reload();
    await expect(page.getByRole("heading", { name: /Welcome Julio/i })).toBeVisible();

    // Authorized: camarero
    await page.getByRole("button", { name: "Call camarero" }).click();
    await expect(page.getByTestId("api-response")).toContainText("got response from camarero");
    await expect(page.getByTestId("api-response")).toContainText('"requestUri": "/camarero"');
    await expect(page.getByTestId("api-response")).toContainText(/"hostname": "camarero-/);

    // Denied: cocinera
    await page.getByRole("button", { name: "Call cocinera" }).click();
    await expect(page.getByTestId("api-response")).toContainText("HTTP 403");

    // Denied: doncella
    await page.getByRole("button", { name: "Call doncella" }).click();
    await expect(page.getByTestId("api-response")).toContainText("HTTP 403");

    // Sign out clears session
    await page.getByRole("button", { name: "Sign out" }).click();
    await expect(page.getByRole("heading", { name: "Please sign in!" })).toBeVisible();
  });

  test("angela (all 3 roles) can call camarero, cocinera, and doncella", async ({
    page,
  }) => {
    await page.goto("/");
    await expect(page.getByRole("heading", { name: "Please sign in!" })).toBeVisible();

    await signIn(page, "angela", "angela");

    await expect(page.getByRole("heading", { name: /Welcome Angela/i })).toBeVisible();
    await expect(page.getByTestId("user-roles")).toContainText("camarero");
    await expect(page.getByTestId("user-roles")).toContainText("cocinera");
    await expect(page.getByTestId("user-roles")).toContainText("doncella");

    for (const service of ["camarero", "cocinera", "doncella"]) {
      await page.getByRole("button", { name: `Call ${service}` }).click();
      await expect(page.getByTestId("api-response")).toContainText(
        `got response from ${service}`
      );
      await expect(page.getByTestId("api-response")).toContainText(
        `"requestUri": "/${service}"`
      );
    }

    await page.getByRole("button", { name: "Sign out" }).click();
    await expect(page.getByRole("heading", { name: "Please sign in!" })).toBeVisible();
  });
});
