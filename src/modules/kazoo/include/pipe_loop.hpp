/*
 * pipe_loop.hpp
 *
 *  Created on: Sep 6, 2018
 *      Author: root
 */

#ifndef SRC_MODULES_KAZOO3_INCLUDE_PIPE_LOOP_HPP_
#define SRC_MODULES_KAZOO3_INCLUDE_PIPE_LOOP_HPP_

#include <ev.h>
#include <ev++.h>
#include <mutex>

#include "pipe.hpp"

namespace kz
{

template <typename T>
class PipeWorker :
		public Pipe,
		public ev::dynamic_loop
{

public:
	PipeWorker() :
		ev::dynamic_loop(ev::AUTO)
	{};

	PipeWorker(int cmd_pipes[2]) :
		Pipe(cmd_pipes),
		ev::dynamic_loop(ev::AUTO)
	{};

	PipeWorker(int in, int out) :
		Pipe(in, out),
		ev::dynamic_loop(ev::AUTO)
	{};

	PipeWorker(const PipeWorker& pipe) :
		Pipe(pipe),
		ev::dynamic_loop(ev::AUTO)
	{};

	virtual ~PipeWorker() { }

	virtual void stop()	{ this->stopper.send(); }

	virtual void start()	{ this->run_loop(); }

	bool was_stopped() { return stopped; }

	bool receive(T Data) {
		std::lock_guard<std::mutex> lck (receive_mutex);
		return receiveMsg(&Data, sizeof(T));
	}

protected:

	void run_loop()
	{
		start_ev_handlers();
		OnStart();
		run(0);
		stop_ev_handlers();
		OnStop();
	}

	virtual void OnData(T msg)	= 0;
	// Periodic tick on the worker's own loop. A worker that takes Kamailio's
	// state only when something arrives (cfg_update in OnData) opts in by
	// returning a period above 0: idle, it then still takes a changed
	// config within one period, and stops holding on to the old one.
	virtual void OnTick() {};
	virtual double tick_interval() { return 0; };
	virtual void OnStartEvHandlers() {};
	virtual void OnStopEvHandlers() {};
	virtual void OnStart() {};
	virtual void OnStop() {};
	// Opt-in to catching SIGTERM/SIGINT through libev (deferred to the next
	// loop iteration). Default false: the process keeps kamailio's sig_usr,
	// which _exit(0)s synchronously — required for workers whose callbacks
	// can block on shared tm/timer locks. See start_ev_handlers().
	virtual bool handle_term_signals() { return false; }

	T Read()
	{
		T msg = NULL;
		if (read(in(), &msg, sizeof(T)) != sizeof(T)) {
			msg = NULL;
		};
		return msg;
	}

	std::mutex receive_mutex;

private:

	// Bound to this worker's own loop from construction. A default-constructed
	// ev++ watcher calls ev_default_loop(0), and the default loop's child
	// watcher takes SIGCHLD away from kamailio's sig_usr in whichever process
	// builds the object. The SIP workers are built in the main process
	// (mod_child_init PROC_MAIN), so main never saw a worker die: no restart,
	// zombies, and the deliveries for the dead worker piling up in shm.
	ev::io data_watcher{raw_loop};
	ev::timer tick_timer{raw_loop};
	ev::async stopper{raw_loop};
	ev::sig sigint{raw_loop};
	ev::sig sigterm{raw_loop};

	bool stopped = false;

	void start_ev_handlers()
	{
		stopper.set(raw_loop);
		stopper.set<PipeWorker, &PipeWorker::on_stop>(this);
		stopper.start();

		data_watcher.set(raw_loop);
		data_watcher.set(in(), ev::READ);
		data_watcher.set<PipeWorker, &PipeWorker::on_data>(this);
		data_watcher.start();

		if (tick_interval() > 0) {
			tick_timer.set(raw_loop);
			tick_timer.set<PipeWorker, &PipeWorker::on_tick>(this);
			tick_timer.start(tick_interval(), tick_interval());
		}

		// Graceful terminate via libev is OPT-IN (handle_term_signals()).
		// ev::sig defers the reaction to the next loop iteration — unsafe
		// for workers whose callbacks can block inside a delivery
		// (t_continue on the shared tm/timer locks): those must die
		// synchronously through kamailio's sig_usr like every other child,
		// or a core.kill teardown may leave them spinning on an orphaned
		// fastlock. The Manager opts in: its loop never touches tm and it
		// must publish the final "Expires: 0" to the nodes exchange on exit
		// (FreeSWITCH benefits from that goodbye). A SIGKILL watcher can never
		// fire — dropped.
		if (handle_term_signals()) {
			sigint.set<PipeWorker, &PipeWorker::on_terminate_signal>(this);
			sigterm.set<PipeWorker, &PipeWorker::on_terminate_signal>(this);

			sigint.set(raw_loop);
			sigterm.set(raw_loop);

			sigint.start(SIGINT);
			sigterm.start(SIGTERM);
		}

		OnStartEvHandlers();
	}

	void stop_ev_handlers()
	{
		OnStopEvHandlers();

		stopper.stop();
		data_watcher.stop();
		tick_timer.stop();
		sigint.stop();
		sigterm.stop();
	}

	void on_tick()
	{
		OnTick();
	}

	void on_stop()
	{
		this->stopped = true;
		this->stopper.stop();
		this->break_loop(ev::ALL);
	}

	void on_terminate_signal(ev::sig& signal, int code)
	{
		AMQP_TRACE << "received signal to terminate";
		signal.stop();
		OnTerminate(code);
		signal.loop.break_loop(ev::ALL);
	}

	virtual void OnTerminate(int signal)
	{
	}

	virtual void on_xdata()
	{
		T msg = NULL;
		while(read(in(), &msg, sizeof(T)) == sizeof(T)) {
			if (msg != NULL) {
				OnData(msg);
			}
			msg = NULL;
		}
	};

	virtual void on_data()
	{
		T msg = NULL;
		if (read(in(), &msg, sizeof(T)) == sizeof(T)) {
			if (msg != NULL) {
				OnData(msg);
			}
		}
	};
};

template <typename T>
class PipeThread :
		public Pipe,
		public ev::dynamic_loop
{
	typedef std::thread thread_t;

public:
	PipeThread() :
		ev::dynamic_loop(ev::AUTO)
	{};

	PipeThread(int cmd_pipes[2]) :
		Pipe(cmd_pipes),
		ev::dynamic_loop(ev::AUTO)
	{};

	PipeThread(int in, int out) :
		Pipe(in, out),
		ev::dynamic_loop(ev::AUTO)
	{};

	PipeThread(const PipeThread& pipe) :
		Pipe(pipe),
		ev::dynamic_loop(ev::AUTO)
	{};

	virtual ~PipeThread() { }

	virtual void stop()	{ this->stopper.send(); }

	/*
	virtual void start()
	{
		this->run_loop();
	}
	*/
	virtual void start()
	{
		AMQP_DBG << "starting PIPE thread";
//		this->m_thread = std::thread(&PipeThread::run_loop_in_thread, this);
		this->m_thread = std::thread(&PipeThread::run_loop, this);
	}

	bool was_stopped() { return stopped; }

	bool receive(T Data) {
		std::lock_guard<std::mutex> lck (receive_mutex);
		return receiveMsg(&Data, sizeof(T));
	}

protected:

	void run_loop()
	{
		start_ev_handlers();
		OnStart();
		run(0);
		stop_ev_handlers();
		OnStop();
	}

	virtual void OnData(T msg)	= 0;
	// Periodic tick on the worker's own loop. A worker that takes Kamailio's
	// state only when something arrives (cfg_update in OnData) opts in by
	// returning a period above 0: idle, it then still takes a changed
	// config within one period, and stops holding on to the old one.
	virtual void OnTick() {};
	virtual double tick_interval() { return 0; };
	virtual void OnStartEvHandlers() {};
	virtual void OnStopEvHandlers() {};
	virtual void OnStart() {};
	virtual void OnStop() {};

	thread_t m_thread;
	std::mutex receive_mutex;

private:

	// Own loop, never the default one: see PipeWorker.
	ev::io data_watcher{raw_loop};
	ev::timer tick_timer{raw_loop};
	ev::async stopper{raw_loop};

	bool stopped = false;

	void start_ev_handlers()
	{
		stopper.set(raw_loop);
		stopper.set<PipeThread, &PipeThread::on_stop>(this);
		stopper.start();

		data_watcher.set(raw_loop);
		data_watcher.set(in(), ev::READ);
		data_watcher.set<PipeThread, &PipeThread::on_data>(this);
		data_watcher.start();

		OnStartEvHandlers();
	}

	void stop_ev_handlers()
	{
		OnStopEvHandlers();

		stopper.stop();
		data_watcher.stop();
	}

	void on_tick()
	{
		OnTick();
	}

	void on_stop()
	{
		this->stopped = true;
		this->stopper.stop();
		this->break_loop(ev::ALL);
        try
        {
    		this->m_thread.join();
        }
        catch (const std::runtime_error &error)
        {
        }
	}


	virtual void on_xdata()
	{
		T msg = NULL;
		while(read(in(), &msg, sizeof(T)) == sizeof(T)) {
			if (msg != NULL) {
				OnData(msg);
			}
			msg = NULL;
		}
	};

	virtual void on_data()
	{
		T msg = NULL;
		if (read(in(), &msg, sizeof(T)) == sizeof(T)) {
			if (msg != NULL) {
				OnData(msg);
			}
		}
	};


};

};

#endif /* SRC_MODULES_KAZOO3_INCLUDE_PIPE_LOOP_HPP_ */
