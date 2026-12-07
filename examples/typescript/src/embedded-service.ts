// Starts an HTTP/1.1 SkirRPC `Service` embedded in an Express app (`skir-client`)
// at http://localhost:8787/myapi (Studio UI: http://localhost:8787/myapi?studio).
//
// Use `Service` from `skir-client` when you want a framework-agnostic HTTP/1.1
// unary RPC dispatcher embedded into an existing HTTP server or serverless
// handler (Express, Fastify, Hono, Next.js, Lambda, etc.).
//
// For a standalone HTTP/2 + streaming SkirRPC server (`RpcServer` from
// `skir-rpc`), see `src/standalone-server.ts` (`npm run standalone-server`).
//
// Run with:
//   npm run embedded-service
//
// Visit http://localhost:8787/ in your browser to send RPCs to the service.
import express, { Request, Response } from "express";
import path from "path";
import { Service, installServiceOnExpressApp } from "skir-client";
import {
  AddUser,
  AddUserRequest,
  AddUserResponse,
  GetUser,
  GetUserRequest,
  GetUserResponse,
} from "../skirout/service";
import { User } from "../skirout/user";

export function createExpressApp(): express.Express {
  const app = express();

  app.use((req, res, next) => {
    res.header("Access-Control-Allow-Origin", "*");
    res.header(
      "Access-Control-Allow-Methods",
      "GET, POST, PUT, DELETE, OPTIONS",
    );
    res.header("Access-Control-Allow-Headers", "*");
    if (req.method === "OPTIONS") {
      res.sendStatus(200);
    } else {
      next();
    }
  });

  app.use(express.static(path.join(__dirname, "../../static")));

  app.get("/", (_req: Request, res: Response) => {
    res.sendFile(path.join(__dirname, "../../static/index.html"));
  });

  const myService = new MyService();

  installServiceOnExpressApp(
    app,
    "/myapi",
    new Service({
      // Optional service configuration goes here
    })
      .addMethod(AddUser, MyService.prototype.addUser.bind(myService))
      .addMethod(GetUser, MyService.prototype.getUser.bind(myService)),
    express.text,
    express.json,
  );

  return app;
}

class MyService {
  async addUser(
    req: AddUserRequest,
    // Add this parameter if you need to access the Express request object
    // (e.g., for headers, cookies, etc.)
    _reqMeta: Request,
  ): Promise<AddUserResponse> {
    const userId = req.user.userId;
    if (userId === 0) {
      throw new Error("User ID cannot be 0");
    }
    this.users[req.user.userId] = req.user;
    return AddUserResponse.create({});
  }

  async getUser(req: GetUserRequest): Promise<GetUserResponse> {
    const user = this.users[req.userId];
    if (user) {
      return GetUserResponse.create({ user: user });
    } else {
      return GetUserResponse.DEFAULT;
    }
  }

  private readonly users: { [id: string]: User } = {};
}

if (require.main === module) {
  const port = 8787;
  createExpressApp().listen(port, () => {
    console.log(
      `Express SkirRPC service running on http://localhost:${port}/ (RPC endpoint: /myapi, Studio: /myapi?studio)`,
    );
  });
}
