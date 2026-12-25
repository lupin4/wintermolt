// irc-framework ships JavaScript only. Surface used by the IRC adapter.
declare module 'irc-framework' {
  export class Client {
    user?: { nick: string };
    on(event: 'privmsg', listener: (message: { nick: string; target: string; message: string }) => void): this;
    on(event: 'registered', listener: () => void): this;
    connect(options: { host: string; port: number; nick: string; tls: boolean; password?: string }): void;
    join(channel: string): void;
    quit(reason: string): void;
    say(target: string, message: string): void;
  }
}
